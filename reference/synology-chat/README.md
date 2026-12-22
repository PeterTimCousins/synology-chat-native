# Synology Chat server reference

`api-operations.json` lists the names and versions of server functions found in Synology Chat's own web client.
It is an index only: it contains no Synology code, and an entry does not mean the app uses that function.

To make it again from your own NAS, save the web client's page as `dump.html` and run:

```sh
./scripts/cache-synology-chat-reference.sh dump.html
python3 scripts/map-chat-api.py <path to synochat-common.js> reference/synology-chat/api-operations.json
```

The downloaded files go into `cache/`. Git ignores that folder because they belong to Synology. Do not publish them.
