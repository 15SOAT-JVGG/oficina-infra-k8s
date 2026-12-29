import importlib.util
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "conta-propria" / "destruir.py"
spec = importlib.util.spec_from_file_location("destruir", SCRIPT)
destruir = importlib.util.module_from_spec(spec)
spec.loader.exec_module(destruir)


def service(namespace, name, kind):
    return {"metadata": {"namespace": namespace, "name": name}, "spec": {"type": kind}}


class DestruirTest(unittest.TestCase):
    def test_removes_dependents_before_the_cluster(self):
        self.assertEqual(
            ["oficina-lambda-auth/homolog/terraform.tfstate", "oficina-billing/homolog/messaging/terraform.tfstate",
             "oficina-infra-db/homolog/terraform.tfstate", "oficina-infra-k8s/terraform.tfstate"],
            destruir.ordered_states([
                "oficina-infra-k8s/terraform.tfstate", "oficina-infra-db/homolog/terraform.tfstate",
                "oficina/config/v1/homolog/upstream.json", "oficina-billing/homolog/messaging/terraform.tfstate",
                "oficina-lambda-auth/homolog/terraform.tfstate"]))

    def test_refuses_unknown_state(self):
        with self.assertRaises(SystemExit):
            destruir.ordered_states(["outro-projeto/terraform.tfstate"])

    def test_selects_only_project_load_balancers(self):
        services = {"items": [service("homolog", "oficina-billing", "LoadBalancer"),
                              service("homolog", "interno", "ClusterIP"),
                              service("kube-system", "alheio", "LoadBalancer")]}
        self.assertEqual([("homolog", "oficina-billing")], destruir.load_balancer_services(services))


if __name__ == "__main__":
    unittest.main()
