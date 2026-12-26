#!/usr/bin/env python3
"""Destrói a infraestrutura da Oficina numa conta própria, a partir dos states do bucket oficina-tfstate-<conta>.

Sem --confirmar <conta>, só mostra o que seria removido. O bucket e as roles ficam para a próxima sessão.
Requer aws, kubectl e terraform. Use as credenciais da role oficina-deploy, que criou o cluster.
"""
import argparse
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import time

REGION = os.environ.get("AWS_REGION", "us-east-1")
CLUSTER = "oficina"
NAMESPACES = {"homolog", "production", "observability", "sonarqube"}
# Quem depende vem antes: Lambda usa o gateway e o banco; o cluster sai por último.
ORDER = ("oficina-lambda-auth/", "oficina-app/", "oficina-billing/", "oficina-execution/",
         "oficina-infra-dynamo/", "oficina-infra-db/", "oficina-infra-k8s/")
# Configuração vazia: tudo que está no state vira remoção, inclusive o que tem prevent_destroy.
EMPTY = """terraform {
  backend "s3" {}
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 5.80" }
  }
}
provider "aws" {
  region              = "%s"
  allowed_account_ids = ["%s"]
}
"""


def run(*args, cwd=None):
    result = subprocess.run(args, cwd=cwd, text=True, capture_output=True, check=False)
    if result.returncode:
        raise SystemExit(f"Falha em {' '.join(args[:3])}:\n{result.stderr[-3000:]}")
    return result.stdout


def aws(*args):
    output = run("aws", *args, "--region", REGION, "--output", "json")
    return json.loads(output) if output.strip() else {}


def ordered_states(keys):
    """Ordena os states por dependência e recusa os que este projeto não conhece."""
    states = [key for key in keys if key.endswith(".tfstate")]
    unknown = [key for key in states if not key.startswith(ORDER)]
    if unknown:
        raise SystemExit("State desconhecido no bucket: " + ", ".join(unknown))
    return sorted(states, key=lambda key: next(i for i, prefix in enumerate(ORDER) if key.startswith(prefix)))


def load_balancer_services(services):
    """Services que criaram balanceador: o Terraform não os conhece e eles continuariam cobrando."""
    return [(item["metadata"]["namespace"], item["metadata"]["name"]) for item in services["items"]
            if item["spec"].get("type") == "LoadBalancer" and item["metadata"]["namespace"] in NAMESPACES]


def remove_load_balancers(confirmed, folder):
    if CLUSTER not in aws("eks", "list-clusters")["clusters"]:
        return
    config = str(folder / "kubeconfig")
    run("aws", "eks", "update-kubeconfig", "--name", CLUSTER, "--region", REGION, "--kubeconfig", config)
    services = json.loads(run("kubectl", "--kubeconfig", config, "get", "services", "-A", "-o", "json"))
    for namespace, name in load_balancer_services(services):
        print(f"balanceador: {namespace}/{name}")
        if confirmed:
            run("kubectl", "--kubeconfig", config, "delete", "service", name, "-n", namespace, "--timeout=300s")


def destroy(bucket, key, account, confirmed, folder):
    # Mesmo diretório para todos os states: o provider tem centenas de MB e só é baixado uma vez.
    folder.mkdir(exist_ok=True)
    (folder / "main.tf").write_text(EMPTY % (REGION, account), encoding="utf-8")
    run("terraform", "init", "-reconfigure", "-input=false", "-no-color", f"-backend-config=bucket={bucket}",
        f"-backend-config=key={key}", f"-backend-config=region={REGION}", "-backend-config=use_lockfile=true",
        cwd=folder)
    addresses = run("terraform", "state", "list", cwd=folder).split("\n")
    managed = [address for address in addresses if address and not address.startswith("data.")]
    print(f"{key}: {len(managed)} recursos")
    for address in managed:
        print(f"  - {address}")
    if confirmed and managed:
        run("terraform", "apply", "-destroy", "-auto-approve", "-input=false", "-no-color", "-lock-timeout=5m",
            cwd=folder)


def leftovers():
    """O que ainda cobraria por hora depois da remoção."""
    found = [f"cluster {name}" for name in aws("eks", "list-clusters")["clusters"] if name == CLUSTER]
    found += [f"banco {db['DBInstanceIdentifier']}" for db in aws("rds", "describe-db-instances")["DBInstances"]
              if db["DBInstanceIdentifier"].startswith("oficina-")]
    found += [f"balanceador {lb['LoadBalancerName']}"
              for lb in aws("elbv2", "describe-load-balancers")["LoadBalancers"]]
    found += [f"balanceador {lb['LoadBalancerName']}"
              for lb in aws("elb", "describe-load-balancers")["LoadBalancerDescriptions"]]
    for reservation in aws("ec2", "describe-instances", "--filters",
                           f"Name=tag:eks:cluster-name,Values={CLUSTER}",
                           "Name=instance-state-name,Values=pending,running")["Reservations"]:
        found += [f"máquina {instance['InstanceId']}" for instance in reservation["Instances"]]
    return found


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--confirmar", metavar="CONTA", help="número da conta AWS; sem ele nada é removido")
    confirmation = parser.parse_args().confirmar
    account = aws("sts", "get-caller-identity")["Account"]
    if confirmation and confirmation != account:
        raise SystemExit(f"As credenciais são da conta {account}, não da {confirmation}.")
    bucket = f"oficina-tfstate-{account}"
    contents = aws("s3api", "list-objects-v2", "--bucket", bucket).get("Contents", [])
    states = ordered_states([item["Key"] for item in contents])
    with tempfile.TemporaryDirectory() as directory:
        root = pathlib.Path(directory)
        remove_load_balancers(bool(confirmation), root)
        for key in states:
            destroy(bucket, key, account, bool(confirmation), root / "terraform")
    if not confirmation:
        print(f"\nNada foi removido. Para remover: --confirmar {account}")
        return
    # Contratos apontam para balanceadores que não existem mais e quebrariam o próximo apply.
    run("aws", "s3", "rm", f"s3://{bucket}/oficina/config/", "--recursive", "--region", REGION)
    for _ in range(20):
        remaining = leftovers()
        if not remaining:
            print("Tudo removido: nenhum cluster, banco, máquina ou balanceador cobrando.")
            return
        time.sleep(15)
    sys.exit("Ainda existe recurso cobrando: " + ", ".join(remaining))


if __name__ == "__main__":
    main()
