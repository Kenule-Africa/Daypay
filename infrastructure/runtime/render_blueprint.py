"""Emit an image-backed Render Blueprint for one already-provisioned environment."""
import argparse
import json
import re

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("environment", choices=("staging", "production"))
parser.add_argument("image", help="published deypay-api image reference with immutable registry digest")
args = parser.parse_args()
if not re.fullmatch(r"[a-z0-9.-]+(?::[0-9]+)?/(?:[a-z0-9._-]+/)*deypay-api@sha256:[0-9a-f]{64}", args.image):
    parser.error("supply the registry digest of the verified deypay-api image")
service = {
    "name": f"deypay-api-{args.environment}",
    "type": "web",
    "runtime": "image",
    "image": {"url": args.image},
    "healthCheckPath": "/health/ready",
    "envVars": [
        {"key": "APP_ENV", "value": args.environment},
        {"key": "CORE_DATABASE_URL", "sync": False},
    ],
}
print(json.dumps({"services": [service]}, indent=2))
