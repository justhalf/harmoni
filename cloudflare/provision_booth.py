"""Print the one-time site verifier SQL, without opening a network connection."""

import argparse
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "server"))
from archive_d1 import D1Error, PROTOCOL, site_verifier  # noqa: E402


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("account_id")
    parser.add_argument("database_id")
    parser.add_argument("key_file", type=Path, help="Path to the protected harmoni.secrets.json file")
    args = parser.parse_args()
    site = args.database_id.lower()
    try:
        keys = json.loads(args.key_file.read_text(encoding="utf-8-sig"))
        verifier = site_verifier(args.account_id.lower(), site, keys)
    except (D1Error, OSError, ValueError, TypeError, AttributeError):
        parser.error("Check the account, database and archive key file.")
    # Only a validated UUID, protocol constant and non-secret verifier are emitted.
    print("INSERT INTO booth_site(id,protocol,site,verifier) "
          f"VALUES (1,'{PROTOCOL}','{site}','{verifier}');")


if __name__ == "__main__":
    main()
