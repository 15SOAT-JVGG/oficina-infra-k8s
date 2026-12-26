# Homolog numa conta AWS própria

Alternativa ao Learner Lab, pensada para uma conta no plano gratuito. Os scripts ficam em `scripts/conta-propria/`.

Contas do plano gratuito podem ficar presas a uma região. Se `aws eks list-clusters` falhar por *service control policy*,
teste outras regiões e use a que responder em `AWS_REGION`, tanto nos scripts quanto nas variables do GitHub.

1. Crie um usuário IAM com chave de acesso (não use a conta root) e configure o `aws` com ele.
2. Rode `ALERT_EMAIL=voce@exemplo.com scripts/conta-propria/preparar.sh`. Ele cria o bucket `oficina-tfstate-<conta>`,
   a `LabRole`, a role `oficina-deploy` e um alerta de custo. Pode ser repetido.
3. Assuma a `oficina-deploy` (`aws sts assume-role`) e grave as credenciais temporárias nos secrets
   `HOMOLOG_AWS_ACCESS_KEY_ID`, `HOMOLOG_AWS_SECRET_ACCESS_KEY` e `HOMOLOG_AWS_SESSION_TOKEN` do environment `homolog`
   de cada repositório. Pelo usuário IAM, a sessão dura até 12 horas.
4. Atualize as variables que apontam para a conta anterior: `TF_STATE_BUCKET`, ARNs de SNS, URLs de SQS e a URL do gateway.
5. Ao terminar, com as credenciais da `oficina-deploy`, rode `scripts/conta-propria/destruir.py` para ver o que será
   removido e repita com `--confirmar <conta>`. O bucket e as roles ficam para a próxima vez.

A `oficina-deploy` é administradora da conta: use uma conta só para este projeto.

O SonarQube (nó dedicado, EBS CSI e banco) vem desligado. Para ligar, mude `enable_sonarqube` neste repositório e no
`oficina-infra-db`.
