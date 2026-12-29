# Um único cluster atende os dois ambientes: homologação e produção ficam em namespaces
# distintos (`homolog` e `production`), criados pelos manifests do repositório oficina-app.
# Essa topologia reduz o custo do Learner Lab, já que cada cluster EKS cobra por hora.

locals {
  availability_zones = length(var.availability_zones) > 0 ? var.availability_zones : [
    for suffix in ["a", "b", "c"] : "${var.aws_region}${suffix}"
  ]
}

data "aws_iam_role" "lab" {
  name = var.lab_role_name
}

# A VPC padrão é a mesma onde o RDS (oficina-infra-db) foi criado, então pods e banco se enxergam
# sem peering. As subnets padrão são públicas, o que dispensa NAT Gateway (custo extra).
data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "cluster" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }

  # As sub-redes privadas criadas para o VPC Link não podem mudar o conjunto já usado
  # pelo EKS/node group nem provocar a substituição do cluster.
  filter {
    name   = "map-public-ip-on-launch"
    values = ["true"]
  }

  filter {
    name   = "availability-zone"
    values = local.availability_zones
  }
}

resource "aws_eks_cluster" "main" {
  name     = var.cluster_name
  version  = var.kubernetes_version
  role_arn = data.aws_iam_role.lab.arn

  vpc_config {
    subnet_ids              = data.aws_subnets.cluster.ids
    endpoint_public_access  = true
    endpoint_private_access = true
  }

  # Access entries: quem cria o cluster (LabRole via credenciais do pipeline) vira administrador,
  # permitindo que o pipeline da aplicação use kubectl com as mesmas credenciais.
  access_config {
    authentication_mode                         = "API_AND_CONFIG_MAP"
    bootstrap_cluster_creator_admin_permissions = true
  }
}

resource "aws_launch_template" "nodes" {
  name_prefix = "${var.cluster_name}-nodes-"
  user_data   = base64encode(file("${path.module}/scripts/node-user-data.mime"))

  # No Learner Lab, os serviços não permitem IRSA/Pod Identity dedicadas. A Hop Limit 2
  # permite que pods usem a LabRole compartilhada; IMDSv2 continua obrigatório.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
    instance_metadata_tags      = "disabled"
  }
}

resource "aws_eks_node_group" "main" {
  cluster_name           = aws_eks_cluster.main.name
  node_group_name_prefix = "${var.cluster_name}-nodes-"
  node_role_arn          = data.aws_iam_role.lab.arn
  subnet_ids             = data.aws_subnets.cluster.ids

  instance_types = var.node_instance_types
  ami_type       = "AL2023_x86_64_STANDARD"
  capacity_type  = "ON_DEMAND"

  launch_template {
    id      = aws_launch_template.nodes.id
    version = aws_launch_template.nodes.latest_version
  }

  scaling_config {
    min_size     = var.node_min_size
    desired_size = var.node_desired_size
    max_size     = var.node_max_size
  }

  update_config {
    max_unavailable = 1
  }

  # O HPA da aplicação cria pods; o número de nós só muda por este recurso.
  lifecycle {
    create_before_destroy = true
    ignore_changes        = [scaling_config[0].desired_size]
  }
}

# SonarQube Community Build needs at least 4 GiB RAM and Elasticsearch host
# tuning. Keep it on a dedicated t3.large so it cannot evict application pods.
resource "aws_eks_node_group" "sonarqube" {
  count = var.enable_sonarqube ? 1 : 0

  cluster_name           = aws_eks_cluster.main.name
  node_group_name_prefix = "${var.cluster_name}-sonarqube-"
  node_role_arn          = data.aws_iam_role.lab.arn
  subnet_ids             = data.aws_subnets.cluster.ids

  instance_types = ["t3.large"]
  ami_type       = "AL2023_x86_64_STANDARD"
  capacity_type  = "ON_DEMAND"

  launch_template {
    id      = aws_launch_template.nodes.id
    version = aws_launch_template.nodes.latest_version
  }

  scaling_config {
    min_size     = 1
    desired_size = 1
    max_size     = 1
  }

  labels = {
    workload = "sonarqube"
  }

  taint {
    key    = "workload"
    value  = "sonarqube"
    effect = "NO_SCHEDULE"
  }

  update_config {
    max_unavailable = 1
  }
}

# Fornece as métricas de CPU/memória consumidas pelo HPA (`kubectl top` e autoscaling/v2).
resource "aws_eks_addon" "metrics_server" {
  cluster_name = aws_eks_cluster.main.name
  addon_name   = "metrics-server"

  depends_on = [aws_eks_node_group.main, aws_eks_node_group.sonarqube]
}

# EBS CSI uses the shared LabRole because Learner Lab cannot create a dedicated
# workload role. The node DaemonSet uses host networking to reach IMDS; the
# cluster's approved metadata hop limit of 2 exposes node-role credentials to
# every pod on these nodes. See the Learner Lab documentation.
resource "aws_eks_addon" "ebs_csi_driver" {
  count = var.enable_sonarqube ? 1 : 0

  cluster_name                = aws_eks_cluster.main.name
  addon_name                  = "aws-ebs-csi-driver"
  addon_version               = "v1.69.0-eksbuild.1"
  configuration_values        = jsonencode({ node = { hostNetwork = true } })
  resolve_conflicts_on_create = "OVERWRITE"

  depends_on = [aws_eks_node_group.main, aws_eks_node_group.sonarqube]
}

# Observability uses emptyDir in the Learner Lab: IAM does not permit the
# dedicated EBS CSI workload role. See observability/README.md.

resource "aws_ecr_repository" "app" {
  name                 = var.ecr_repository_name
  image_tag_mutability = "MUTABLE"
  force_delete         = true

  image_scanning_configuration {
    scan_on_push = true
  }
}

resource "aws_ecr_lifecycle_policy" "app" {
  repository = aws_ecr_repository.app.name

  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Mantém apenas as ${var.ecr_images_to_keep} imagens mais recentes"
      selection = {
        tagStatus   = "any"
        countType   = "imageCountMoreThan"
        countNumber = var.ecr_images_to_keep
      }
      action = {
        type = "expire"
      }
    }]
  })
}

resource "aws_ecr_repository" "billing" {
  name                 = "oficina-billing"
  image_tag_mutability = "MUTABLE"
  force_delete         = true

  image_scanning_configuration {
    scan_on_push = true
  }
}

resource "aws_ecr_lifecycle_policy" "billing" {
  repository = aws_ecr_repository.billing.name

  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Mantém apenas as ${var.ecr_images_to_keep} imagens mais recentes"
      selection = {
        tagStatus   = "any"
        countType   = "imageCountMoreThan"
        countNumber = var.ecr_images_to_keep
      }
      action = {
        type = "expire"
      }
    }]
  })
}

resource "aws_ecr_repository" "execution" {
  name                 = "oficina-execution"
  image_tag_mutability = "MUTABLE"
  force_delete         = true

  image_scanning_configuration {
    scan_on_push = true
  }
}

resource "aws_ecr_lifecycle_policy" "execution" {
  repository = aws_ecr_repository.execution.name

  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Mantém apenas as ${var.ecr_images_to_keep} imagens mais recentes"
      selection = {
        tagStatus   = "any"
        countType   = "imageCountMoreThan"
        countNumber = var.ecr_images_to_keep
      }
      action = {
        type = "expire"
      }
    }]
  })
}
