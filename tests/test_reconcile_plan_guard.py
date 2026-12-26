import importlib.util
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "reconcile-plan-guard.py"
spec = importlib.util.spec_from_file_location("reconcile_plan_guard", SCRIPT)
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)

WEBHOOK = "POST /v1/public/payments/mercado-pago/webhook"


def plan(address, *actions):
    return {"resource_changes": [{"address": address, "change": {"actions": list(actions)}}]}


class ReconcilePlanGuardTest(unittest.TestCase):
    def test_accepts_billing_public_route_of_the_environment(self):
        guard.validate(plan(f'aws_apigatewayv2_route.billing_public["homolog|{WEBHOOK}"]', "create"), "homolog")

    def test_rejects_billing_public_route_of_another_environment(self):
        with self.assertRaises(ValueError):
            guard.validate(plan(f'aws_apigatewayv2_route.billing_public["production|{WEBHOOK}"]', "create"), "homolog")

    def test_rejects_resources_outside_the_gateway(self):
        with self.assertRaises(ValueError):
            guard.validate(plan("aws_eks_cluster.main", "update"), "homolog")


if __name__ == "__main__":
    unittest.main()
