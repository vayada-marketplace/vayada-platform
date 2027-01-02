import datetime
import importlib.util
import unittest
from pathlib import Path

path = Path(__file__).with_name("legacy-archive.py")
spec = importlib.util.spec_from_file_location("legacy_archive", path)
archive = importlib.util.module_from_spec(spec)
spec.loader.exec_module(archive)


class LegacyArchiveTest(unittest.TestCase):
    def test_presign_matches_the_example_in_the_aws_documentation(self):
        url = archive.presign("GET", "examplebucket.s3.amazonaws.com", "test.txt", "AKIAIOSFODNN7EXAMPLE",
                              "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", 86400,
                              datetime.datetime(2013, 5, 24), region="us-east-1")
        self.assertTrue(url.endswith("X-Amz-Signature=aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404"))

    def test_only_the_dump_gets_database_secrets_and_no_task_gets_a_role(self):
        for step, order in (("backup", ["postgres", "transfer"]), ("restore-test", ["transfer", "postgres"])):
            definition = archive.task_definition(step, "image", "script", "ca")
            self.assertNotIn("taskRoleArn", definition)
            first, last = definition["containerDefinitions"]
            self.assertEqual([first["name"], last["name"]], order)
            # The second container starts only after the first succeeded, and its end ends the task.
            self.assertEqual((first["essential"], last["essential"]), (False, True))
            self.assertEqual(last["dependsOn"], [{"containerName": first["name"], "condition": "SUCCESS"}])
            secrets = {c["name"]: [s["name"] for s in c.get("secrets", [])] for c in (first, last)}
            expected = ["PMS_URL", "BOOKING_URL", "AUTH_URL"] if step == "backup" else []
            self.assertEqual(secrets, {"postgres": expected, "transfer": []})
            self.assertLess(len(archive.json.dumps(definition)), 60000)


if __name__ == "__main__":
    unittest.main()
