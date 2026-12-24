# Private D1 intake

**Leave the archive off for the booth pilot.** Live translation, recording and shutdown work through the existing booth and tunnel. A D1 receipt confirms private storage only. It grants no public access, review rights or email delivery.

## Commissioning on a test site

Use the matching source checkout for the files below. The installation includes these instructions. It does not deploy a Worker or provision a database.

1. Create a dedicated empty D1 database for the `harmoni-booth-1` contract. Record the account ID and database UUID. Apply `cloudflare/migrations/0001_booth.sql` once. Keep earlier Worker schemas and existing databases separate.
2. On the trusted release computer, prepare a protected `harmoni.secrets.json` outside the checkout. Give `PHRASE_KEY`, `SNAPSHOT_KEY` and `RECEIPT_KEY` independent random 32-byte values encoded as hex.
3. In the server Python environment with `httpx`, run the command below from the source root. Apply the single printed INSERT to that same database. The offline tool binds the site to its account, database and keys.
4. While hosting is stopped, open **Maintenance → Set up online archive**. Verify the Viewer origin, enter the account ID, database UUID and dedicated D1 write token, then import the keys. Keep the connector and deployment credentials separate. **Check connection** writes a setup probe. **Save draft** leaves transfers disabled.

```sh
python cloudflare/provision_booth.py ACCOUNT_ID DATABASE_ID /private/path/harmoni.secrets.json
```

## Before activation

Use synthetic data. Run the [booth qualification worksheet](booth-qualification.md) and later repeat the integration checks with the matched Worker and Viewer. Verify lost replies, expired ownership, a second host, stopped recovery and independent D1 and Worker outages. Only a separately approved activation enrols new services. Earlier services stay local.

The booth sends signed metadata and ordered passage parts directly to D1. Keep audio, raw passphrases and signing keys out of intake. Verify receipt chains, exact service revisions and day proofs before consuming records. Keep disputed or interrupted work private. Preserve newer edits, revocations and delivery decisions. The full consumer contract is in `cloudflare/README.md` in the matching checkout.

[Return to booth setup and sync recovery](booth-archive.md)
