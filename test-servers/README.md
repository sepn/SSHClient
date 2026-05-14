# Test SSH servers

Two throwaway sshd containers for exercising the iOS client. The keypairs in
`keys/` are committed on purpose — they only ever authorize `testuser` against
these local containers. **Never reuse them for anything real.**

Two test keys cover both supported private-key formats:

- `test_key` — ECDSA P-256, **PKCS8 / named-curve PEM** (`-----BEGIN PRIVATE
  KEY-----`). swift-crypto's `pemRepresentation` init accepts this form but
  rejects the explicit-curve SEC1 form that `ssh-keygen -m PEM` produces by
  default; we convert with `openssl pkcs8 -topk8`.
- `test_key_ed25519` — ed25519, **OpenSSH format** (`-----BEGIN OPENSSH
  PRIVATE KEY-----`). The `ssh-keygen` default. Parsed by `OpenSSHKeyParser`
  in the app.

Both pubkeys are in `key/authorized_keys`, so the same `ssh-key` container
accepts either.

To regenerate:

```sh
# PKCS8 ECDSA
ssh-keygen -t ecdsa -b 256 -m PEM -f /tmp/k -N "" -C "ios-ssh-client-test-only"
openssl pkcs8 -topk8 -nocrypt -in /tmp/k -out keys/test_key
mv /tmp/k.pub keys/test_key.pub

# OpenSSH ed25519
ssh-keygen -t ed25519 -N "" -C "ios-ssh-client-ed25519-test" -f keys/test_key_ed25519

cat keys/test_key.pub keys/test_key_ed25519.pub > key/authorized_keys
```

## Run both

```sh
cd test-servers
docker compose up --build
```

This exposes:

| Container      | Host port | Auth     | Credentials                           |
| -------------- | --------- | -------- | ------------------------------------- |
| `ssh-password` | `2222`    | password | `testuser` / `testpass`               |
| `ssh-key`      | `2223`    | key only | `testuser` + `keys/test_key`          |

## Add to the iOS app

In the simulator, in **Add Server**, point at `127.0.0.1` (or your Mac's LAN IP
if running on a device):

- **Password server** — host `127.0.0.1`, port `2222`, user `testuser`,
  password `testpass`.
- **Key server** — host `127.0.0.1`, port `2223`, user `testuser`, toggle
  *Use SSH Key* and pick either `keys/test_key` (PKCS8 ECDSA) or
  `keys/test_key_ed25519` (OpenSSH ed25519). The picker needs a file URL the
  simulator can reach; drag the key file onto the simulator window (it lands
  in the Files app under *On My iPhone › SSHClient*).

## Sanity-check from the host first

```sh
ssh -p 2222 testuser@127.0.0.1                      # password: testpass
ssh -p 2223 -i keys/test_key testuser@127.0.0.1     # key auth
```

If those work, the iOS client should too.

## Tear down

```sh
docker compose down
```
