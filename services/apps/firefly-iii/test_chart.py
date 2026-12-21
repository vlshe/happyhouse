import os
import pathlib
import subprocess
import tempfile
import unittest

import yaml


ROOT = pathlib.Path(__file__).resolve().parents[3]
CHART = pathlib.Path(__file__).resolve().parent


class ChartTest(unittest.TestCase):
    def test_chart_exists(self):
        self.assertTrue((CHART / "Chart.yaml").is_file(), "Firefly III chart is missing")

    def test_rendered_resources(self):
        if not (CHART / "Chart.yaml").is_file():
            self.skipTest("chart is not implemented")
        result = subprocess.run(
            ["helm", "template", "firefly-iii", str(CHART), "--namespace", "default", "--set", "infisical.projectId=test-project-id", "--set", "ingress.enabled=true"],
            capture_output=True, text=True, check=True,
        )
        objects = list(yaml.safe_load_all(result.stdout))
        by_kind = {obj["kind"]: obj for obj in objects if obj}
        app = by_kind["Deployment"]["spec"]["template"]["spec"]["containers"][0]
        self.assertEqual(app["image"], "fireflyiii/core:version-6.7.21@sha256:61f9a3ea1555ffa5335e4c2c40eb650a7a501e3609f056552bdef2157732d929")
        env = {item["name"]: item for item in app["env"]}
        for name in ("APP_KEY", "DB_PASSWORD"):
            self.assertIn("secretKeyRef", env[name]["valueFrom"])
        self.assertEqual(env["DB_CONNECTION"]["value"], "pgsql")
        self.assertEqual(env.get("APP_LOG_LEVEL", {}).get("value"), "error")
        self.assertEqual(env.get("AUDIT_LOG_LEVEL", {}).get("value"), "emergency")
        self.assertEqual(env.get("NGINX_ACCESS_LOG", {}).get("value"), "/dev/null")
        self.assertTrue(env.get("TRUSTED_PROXIES"))
        self.assertTrue(any(m["mountPath"] == "/var/www/html/storage/upload" for m in app["volumeMounts"]))
        self.assertIn("PersistentVolumeClaim", by_kind)
        self.assertEqual(by_kind["Service"]["spec"]["type"], "ClusterIP")
        self.assertEqual(by_kind["Service"]["metadata"]["namespace"], "default")
        cron = by_kind["CronJob"]["spec"]
        self.assertEqual(cron["concurrencyPolicy"], "Forbid")
        container = cron["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]
        self.assertIn("firefly-iii:cron", " ".join(container["command"]))
        self.assertNotIn("STATIC_CRON_TOKEN", " ".join(container["command"]))
        self.assertIn("resources", app)
        self.assertIn("startupProbe", app)
        self.assertIn("livenessProbe", app)
        self.assertIn("readinessProbe", app)
        route = by_kind["IngressRoute"]["spec"]["routes"][0]
        self.assertIn("!PathPrefix(`/api/v1/cron`)", route["match"])
        self.assertTrue(route.get("middlewares"), "private ingress middleware is missing")
        allowlist = by_kind["Middleware"]["spec"]["ipAllowList"]
        self.assertEqual(allowlist["ipStrategy"]["depth"], 1)
        self.assertNotIn("0.0.0.0/0", allowlist["sourceRange"])

    def test_security_defaults(self):
        result = subprocess.run(
            ["helm", "template", "firefly-iii", str(CHART), "--namespace", "default", "--set", "infisical.projectId=test-project-id"],
            capture_output=True, text=True, check=True,
        )
        objects = {o["kind"]: o for o in yaml.safe_load_all(result.stdout) if o}
        self.assertNotIn("IngressRoute", objects)
        self.assertNotIn("Middleware", objects)
        app = objects["Deployment"]["spec"]["template"]["spec"]["containers"][0]
        env = {e["name"]: e for e in app["env"]}
        self.assertEqual(env.get("COOKIE_SECURE", {}).get("value"), "true")
        self.assertNotIn("STATIC_CRON_TOKEN", env)
        self.assertNotIn("STATIC_CRON_TOKEN", result.stdout)
        for name in ("startupProbe", "readinessProbe"):
            self.assertEqual(app[name].get("httpGet", {}).get("path"), "/health")
        self.assertIn("tcpSocket", app["livenessProbe"])
        self.assertEqual(objects["PersistentVolumeClaim"]["metadata"].get("annotations", {}).get("helm.sh/resource-policy"), "keep")

    def test_cron_sanitizes_failures(self):
        result = subprocess.run(
            ["helm", "template", "firefly-iii", str(CHART), "--namespace", "default", "--set", "infisical.projectId=test-project-id"],
            capture_output=True, text=True, check=True,
        )
        objects = [o for o in yaml.safe_load_all(result.stdout) if o and o["kind"] == "CronJob"]
        command = objects[0]["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["command"]
        with tempfile.TemporaryDirectory() as tmp:
            php = pathlib.Path(tmp) / "php"
            php.write_text('#!/bin/sh\nprintf "%s\\n" "$FAKE_OUTPUT"\nexit "$FAKE_EXIT"\n')
            php.chmod(0o755)
            env = {**os.environ, "PATH": tmp + os.pathsep + os.environ["PATH"]}
            for output, status, expected in (("success", "0", 0), ("[x] private-financial-data", "0", 1), ("private-financial-data", "1", 1)):
                run = subprocess.run(command, env={**env, "FAKE_OUTPUT": output, "FAKE_EXIT": status}, capture_output=True, text=True)
                self.assertEqual(run.returncode, expected)
                self.assertNotIn("private-financial-data", run.stdout + run.stderr)

    def test_deploy_apps_never_deploys_firefly(self):
        script = (ROOT / "scripts/deploy-apps.sh").read_text()
        library = '''#!/bin/bash
REPO_ROOT="$TEST_ROOT"
load_env() { :; }
is_dry_run() { [ "${DRY_RUN:-0}" = 1 ]; }
ensure_namespace() { :; }
kube() { printf 'kube %s\\n' "$*" >> "$TEST_LOG"; }
helm_release() { printf 'helm %s\\n' "$*" >> "$TEST_LOG"; }
helm_release_present() { return 1; }
'''
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp)
            (path / "deploy-apps.sh").write_text(script)
            (path / "lib.sh").write_text(library)
            for enabled, dry_run in (("0", "0"), ("0", "1"), ("1", "0"), ("1", "1")):
                log = path / "calls"
                log.write_text("")
                env = {**os.environ, "TEST_ROOT": tmp, "TEST_LOG": str(log), "DRY_RUN": dry_run, "FIREFLY_ENABLED": enabled}
                subprocess.run(["bash", str(path / "deploy-apps.sh")], env=env, capture_output=True, text=True, check=True)
                calls = log.read_text().splitlines()
                self.assertEqual([line for line in calls if "firefly-iii" in line], [])
                for name in ("n8n", "monobank-parser", "kredobank-parser"):
                    self.assertTrue(any(line.startswith(f"helm {name} ") for line in calls))

    def test_network_policy_limits_ingress(self):
        result = subprocess.run(
            ["helm", "template", "firefly-iii", str(CHART), "--namespace", "default", "--set", "infisical.projectId=test-project-id"],
            capture_output=True, text=True, check=True,
        )
        objects = {o["kind"]: o for o in yaml.safe_load_all(result.stdout) if o}
        self.assertIn("NetworkPolicy", objects)
        policy = objects["NetworkPolicy"]["spec"]
        self.assertEqual(policy["podSelector"]["matchLabels"], objects["Deployment"]["spec"]["selector"]["matchLabels"])
        self.assertEqual(policy["policyTypes"], ["Ingress"])
        rule = policy["ingress"][0]
        self.assertEqual(rule["ports"], [{"protocol": "TCP", "port": 8080}])
        self.assertEqual(rule["from"], [
            {"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "n8n"}}, "podSelector": {"matchLabels": {"app.kubernetes.io/name": "n8n", "app.kubernetes.io/component": "main"}}},
            {"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "n8n"}}, "podSelector": {"matchLabels": {"app.kubernetes.io/name": "firefly-backfill"}}},
            {"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "traefik"}}},
        ])

    def test_migration_init_container_commands(self):
        result = subprocess.run(
            ["helm", "template", "firefly-iii", str(CHART), "--namespace", "default", "--set", "infisical.projectId=test-project-id"],
            capture_output=True, text=True, check=True,
        )
        deployment = next(o for o in yaml.safe_load_all(result.stdout) if o and o["kind"] == "Deployment")
        pod = deployment["spec"]["template"]["spec"]
        self.assertTrue(pod.get("initContainers"), "migration init container is missing")
        init = pod["initContainers"][0]
        self.assertEqual(init["image"], pod["containers"][0]["image"])
        self.assertEqual(init["env"], pod["containers"][0]["env"])
        command = init["command"]
        with tempfile.TemporaryDirectory() as tmp:
            php = pathlib.Path(tmp) / "php"
            php.write_text('#!/bin/sh\nprintf "%s\\n" "$*" >> "$TEST_LOG"\n[ "${2:-}" != "$FAIL_COMMAND" ]\n')
            php.chmod(0o755)
            log = pathlib.Path(tmp) / "calls"
            env = {**os.environ, "PATH": tmp + os.pathsep + os.environ["PATH"], "TEST_LOG": str(log)}
            for failure in ("", "firefly-iii:create-database", "migrate", "firefly-iii:upgrade-database"):
                log.write_text("")
                run = subprocess.run(command, env={**env, "FAIL_COMMAND": failure}, capture_output=True, text=True)
                self.assertEqual(run.returncode == 0, failure == "")
                if not failure:
                    self.assertEqual(log.read_text().splitlines(), ["artisan firefly-iii:create-database", "artisan migrate --seed --no-interaction --force", "artisan firefly-iii:upgrade-database"])

    def test_tenant_policy_is_configurable(self):
        result = subprocess.run(
            ["helm", "template", "postgresql-operator", str(ROOT / "services/infra/postgresql-operator"), "--namespace", "infra", "--set", "infisical.projectId=test-project-id", "--set", "tenants.firefly-iii.enabled=true", "--set", "tenants.n8n.databaseDeletionPolicy=Orphan", "--set", "tenants.firefly-iii.databaseDeletionPolicy=Delete"],
            capture_output=True, text=True, check=True,
        )
        databases = {o["metadata"]["name"]: o for o in yaml.safe_load_all(result.stdout) if o and o["kind"] == "Database"}
        self.assertEqual(databases["n8n"]["spec"].get("deletionPolicy"), "Orphan")
        self.assertEqual(databases["firefly-iii"]["spec"].get("deletionPolicy"), "Delete")
        self.assertNotIn("deletionPolicy", databases["finance"]["spec"])

    def test_tenant_disabled_by_default_and_orphan_when_enabled(self):
        default_render = subprocess.run(
            ["helm", "template", "postgresql-operator", str(ROOT / "services/infra/postgresql-operator"), "--namespace", "infra", "--set", "infisical.projectId=test-project-id"],
            capture_output=True, text=True, check=True,
        )
        self.assertNotIn("firefly-iii", default_render.stdout)

        enabled_render = subprocess.run(
            ["helm", "template", "postgresql-operator", str(ROOT / "services/infra/postgresql-operator"), "--namespace", "infra", "--set", "infisical.projectId=test-project-id", "--set", "tenants.firefly-iii.enabled=true"],
            capture_output=True, text=True, check=True,
        )
        objects = list(yaml.safe_load_all(enabled_render.stdout))
        databases = {o["metadata"]["name"]: o for o in objects if o and o["kind"] == "Database"}
        self.assertEqual(databases["firefly-iii"]["spec"].get("deletionPolicy"), "Orphan")
        self.assertNotIn("deletionPolicy", databases["n8n"]["spec"])
        self.assertNotIn("deletionPolicy", databases["finance"]["spec"])
        self.assertTrue(all("deletionPolicy" not in o["spec"] for o in objects if o and o["kind"] in ("Role", "Grant")))


if __name__ == "__main__":
    unittest.main()
