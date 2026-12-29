# Strongbox sync protocol 2

This is the contract between a Strongbox device and the sync server in `server/`. Both are built from this file. The server stores encrypted envelopes, device records and wrapped keys. It holds no key it could use, and it learns neither the name, the project nor the value of a secret.

An **item** is one secret with its notes. A **device** is one machine that joined the server. A **vault** is the set of items that the devices of one server share. A **revision** is one accepted state of an item, a removal included.

## Conventions

- Every route lies under `/v2`. Bodies are JSON in UTF-8, with `Content-Type: application/json`. A reader ignores fields it does not know.
- `<...>` stands for a value. In text that goes into an HMAC, a signature or associated data, numbers are decimal without leading zeros.
- The examples hold made-up values. A ciphertext that ends in `...` is shortened; the one under "Envelope" stands in full.
- Bytes are standard base64 with padding, unless this file says hex. Hex is lowercase.
- `vaultId`, `deviceId` and `recordId` are 16 random bytes in hex. `itemId` is 32 bytes in hex, `inviteId` 16 bytes in hex.
- Times are UTC text such as `2030-01-05T09:30:00Z`. The server's clock decides about invites and failed sign-ins.
- Revisions, key epochs and entry numbers are whole numbers from 1 up. Revisions and key epochs are signed 64-bit numbers, written as plain JSON numbers, and no reader may round them. Revision 0 marks an envelope that is no revision, and `expectedRevision` 0 means that the server has none.
- HKDF is HKDF-SHA256 with an empty salt, the given text in UTF-8 as `info`, and 32 bytes of output unless stated.
- HMACs are HMAC-SHA256 over UTF-8 text, written in hex, and compared in constant time. Fields in that text are joined with `|`. A device name stands in it as the base64 of its UTF-8 bytes.
- Signatures are ECDSA over the curve P-256 with SHA-256, over UTF-8 text built like that of an HMAC. A signature is the 64 bytes `r` and `s` one after the other, in base64. A public signing key is the DER form SubjectPublicKeyInfo in base64, and a reader refuses one on another curve. The server checks no signature. Devices do.
- A `publicKey` is the text that `age` gives, starting with `age1`. A field with a `|` in it goes into no HMAC and no signature: the request or record that holds it is refused.

## Transport and sign-in

The server listens on `127.0.0.1` only. Other devices reach it through a proxy that speaks HTTPS. A client requires HTTPS, except for `127.0.0.1`, follows no redirect and sends its token only to the server it joined.

- **Device token.** The device makes 32 random bytes and writes them as base64. It sends that text as `Authorization: Bearer <token>`. The server stores only `tokenHash`, the hex SHA-256 of the text, and compares in constant time.
- **Admin token.** Whoever starts the server gives it on stdin. The server writes it nowhere, neither to a file nor to its log. Only `POST /v2/first` accepts it, in the same header.
- **Routes without a token.** `GET /v2/health`, `POST /v2/join` and `GET /v2/join/:id` need none. All others but `POST /v2/first` need the token of an active device. A missing, a wrong and a revoked token give the same 401.
- **Failed sign-ins.** An answer 401 counts as a failure of the sender's address, which is the header `CF-Connecting-IP` when present and else the address of the connection. After 10 failures within 10 minutes, every route but `GET /v2/health` answers that address with 429 until 10 minutes have passed since the first of them.
- **Body size.** A request body above 1 MB (1,048,576 bytes) is refused.

### Statuses

An error answer is `{ "error": "<word>" }` and holds no other detail, but for the fields that a route names with its 409. The log holds no body and no token.

| Status | Word | Meaning |
|---|---|---|
| 200 | | Done. What the request asked for is stored |
| 400 | `bad-request` | The body is not JSON, a field is missing or malformed, a number is out of its bounds, or IDs in body and path differ |
| 401 | `unauthorized` | No valid token |
| 403 | `forbidden` | A valid token, but for something that belongs to another device |
| 404 | `not-found` | No such route, device or live invite |
| 409 | `conflict` | The stored state is not the one the request was made for. Nothing was stored |
| 413 | `too-large` | The body is above the limit |
| 429 | `too-many-failures` | Too many failed sign-ins from this address |
| 500 | `server-error` | The request failed. Nothing of it was stored |
| 503 | `busy` | The database stayed busy for 5 seconds. Nothing was stored |

Checks run in the order 429, 409 of `POST /v2/first`, 401, 413, 400, 403, 404, 409. A client tries 429 and 5xx again twice with growing pauses. No answer at all leaves open whether the request was stored, see "Lost answers".

## Keys

| Key | Made | Used for |
|---|---|---|
| `baseKey` | 32 random bytes, once, by the first device | Item IDs and `base`. It never changes, whatever the key epoch |
| Vault key of an epoch | 32 random bytes, by the first device for epoch 1 and by the maker of each later one, see "Key epochs" | Envelopes |
| `age` key pair | By each device for itself | Receiving wrapped keys. The private half never leaves the device |
| Signing key pair | By each device for itself, together with its `age` key pair and its token | Signing device records, revocations and key epochs. The private half never leaves the device |

Keys derived with HKDF:

| Derived key | From | `info` |
|---|---|---|
| Item ID key | `baseKey` | `strongbox-sync/2 item-id` |
| Base key | `baseKey` | `strongbox-sync/2 base` |

**Wrapped keys.** `wrappedKeys` is the base64 of an `age` file, encrypted to one device's public key. Inside is the JSON

```json
{ "format": 2, "vaultId": "<vaultId>", "baseKey": "<base64>", "keys": [ { "epoch": 1, "madeBy": "<deviceId>", "key": "<base64>" } ] }
```

It holds every vault key that the wrapping device has, so its receiver can also open old envelopes. `keys` goes by rising epoch, and `madeBy` names the device that made the epoch. Where the wrapping device holds two keys with one epoch number, both stand in it, and the one it seals with comes last. `age` does not say who wrapped a file. So the wrapped keys of a key epoch travel with the signature of its maker, and those of an approval with an HMAC made with the invite secret. A device checks that before it opens them.

The file of an approval also holds the approving device's list of devices, with the new device on it, see "The list of devices":

```json
"devices": [ { "deviceId": "<deviceId>", "publicKey": "age1...", "signingKey": "<base64>", "approvedBy": "<deviceId>", "revoked": false } ]
```

## Item ID

The internal name of an item is its name, or `<name>::<project>` for an item of a project, spelled as the vault has it.

`itemId` = hex of HMAC-SHA256(item ID key, internal name in UTF-8).

One name is one item on every device and in every key epoch, and the server learns no name.

## Payloads

An item, and a content that is only kept:

```
{ "format": 2, "kind": "item" | "kept", "itemId", "recordId", "name", "project" | null,
  "value", "deleted": false,
  "notes": { "purpose", "usedBy", "owner", "rotationDays", "status", "oldName" },
  "lastRotated", "changedAt", "changedBy": "<deviceId>", "settles": [ "<base>" ] }
```

- A removal is a **tombstone**: `deleted` is true, and `value` and `notes` are missing.
- `recordId` names the change record that made the revision. It is null in a step on the way to a revision out of reach, see "Steps". In a payload of kind `kept` it is null, because a kept content is no accepted change.
- `settles` is empty but for a revision that decides a conflict, or the first of its steps. In a payload of kind `kept` it is always empty.
- `usedBy` is a list of texts, `rotationDays` a whole number, the other notes are texts.
- `lastRotated` and `changedAt` are shown to people and play no part in any decision.

An open conflict:

```
{ "format": 2, "kind": "conflict", "itemId", "name", "project" | null, "foundAt",
  "choices": [ { "origin": "record" | "outside" | "server", "payload": <payload> } ] }
```

Choice 0 is what the server has, 1 the newest value kept on that device, 2 and up the older ones. The payload of choice 0 has kind `item`, those of the others have kind `kept`. Where the server has nothing, choice 0 is a tombstone without `recordId`. `origin` tells people where a choice comes from and plays no part in any decision:

- `record`: a change that was made through Strongbox on that device.
- `outside`: a content that was found on that device and was written past Strongbox.
- `server`: a content that came from the server. Choice 0 always has this origin. A later choice has it when the device got the content from the server earlier.

## Normal form and `base`

`base` stands for a content without showing it. Two contents are the same when their `base` is the same. `valueBase` is the same over the value alone.

The normal form is a sequence of lines, one for each field that is there:

```
<field>:<number of UTF-8 bytes>:<text in UTF-8><line feed>
```

1. The fields come in this order: `name`, `project`, `deleted`, `value`, `purpose`, `usedBy`, `owner`, `rotationDays`, `status`, `oldName`.
2. A field or note that is null, empty text or an empty list is left out, and so is a `status` of `keep`. Missing notes are the same as empty ones. `value` always stands when the content is no removal, even when it is empty.
3. `usedBy` gives one line for each of its entries, in their order, without the empty ones. A single text counts as a list of one.
4. `rotationDays` is decimal without leading zeros. The number 90 and the text `90` are equal.
5. A removal has the line `deleted:4:true` and neither `value` nor notes. In every other content `deleted` is left out.
6. Texts are taken as they are: no trimming, no change of case, line ends or Unicode form. There is no byte order mark, and the last line ends with a line feed too.

`base` = hex of HMAC-SHA256(base key, the whole normal form). `valueBase` = hex of HMAC-SHA256(base key, only the `value` line, or the `deleted` line of a removal).

## Envelope

All the server and the proxy see of an item:

```json
{
  "itemId": "37dc741c2aea6e3f954ad083acbc76d7d070c0abe9a71a6475f5c52075b2f143",
  "revision": 1,
  "keyEpoch": 1,
  "nonce": "QEFCQ0RFRkdISUpL",
  "tag": "k5m6wl5ZCmdjk8U3gItslA==",
  "ciphertext": "uXbb7iIbpH9wCGIEpyE4HHesp6GcNMKzTNK2aRSPokuuMSU8BevFRXqjDOevsdaO6P3aVoTf5Jwa1PFTR8Y2cgLWzL9xEwsyiSwwRlW7B1A5JRXagoaepiIEFKAXbQZFtiMhoR7Xve2G/ZMlZQxravZhi2fz7GPI5+Oj2hj+CJLNc/EMm+QUdGTPAX7MmgMzODUsqeJ2Pznp9N3WTZXmizXgZFNv75XoU/13y3hmVOi6aQ6dn1ghodmABZ+Oy4Bix51cB6x9sh4N0uM1lwFgn/mLUVbzylEEnQdjEjEK79w43AIu8fMraPK7kTyGG9NFdMErtvjqFRLHNxZG6NE4au1fBm3pv8Wph71wD0orKhG7FTIzzpRYW1M8nQ8akL+6jgsHl8qP4PdMPZsxud5x97EPi1Hr3TrcqJ4lEPjShC5eUHtHeVTnRbmrE2VjBSbEmWWNPACHvtM0rz3dvAg7uCgE0snFfsJiaOj+xZ5ls9MnCI+Q0zJs6sv1PbRRf6G1UecrY16J0GxMsDxpN3kCA33X/6xMbPupHwKHyxLzYFV4dc8wvc8B5uoQJFFlFxp7u2BBT2v87ODafffCLEH2D0Ftqt6nARQ3crvLfuGaUlSYH2yG1A==",
  "deviceId": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1",
  "updatedAt": "2030-01-05T09:30:01Z"
}
```

- The plaintext is the payload as JSON in UTF-8. The cipher is AES-256-GCM with the vault key of `keyEpoch`, a fresh random 12-byte `nonce` for every envelope, and a 16-byte `tag`.
- The associated data is the UTF-8 text `strongbox-sync/2|<vaultId>|<itemId>|<revision>|<keyEpoch>`. So an envelope opens only as the item, the revision, the vault and the epoch it was made for.
- A client sends `itemId`, `revision`, `keyEpoch`, `nonce`, `tag` and `ciphertext`. The server adds `deviceId`, from the token, and `updatedAt`, from its clock. A `deviceId` sent along must be the sender's own, else the answer is 403. A sent `updatedAt` is ignored.
- `deviceId` and `updatedAt` are the server's word. Which device made a change is told by `changedBy` in the payload.
- An envelope of kind `item` has a revision from 1 up. A **kept envelope** and a **conflict envelope** have revision 0.

After decrypting, a reader checks that `itemId` inside equals the one outside, that `kind` is one it asked for, and for kind `item` that `itemId` follows from name and project. For an envelope with revision 0 out of the history it asks for `kept` and `conflict`, and `kind` tells which it is. An envelope **does not open** when a check fails or when the device lacks the key. What happens then depends on where it stands:

- **The current envelope of an item.** The device skips the item, names its ID and changes nothing of it. "An envelope that does not open" under "Conflicts" gives the way out.
- **An envelope in the history, or a conflict envelope of another device.** The device passes over this one envelope and names it. It adds nothing to the known contents, and the item is synced as usual.

**Which key.** A device seals with the vault key of the highest epoch that counts on it, see "Key epochs". Where no epoch counts, or the maker of the highest one is revoked on its list, it makes a new epoch first and seals nothing until that is stored. A device can hold two keys with the same epoch number, after a restore of the server. Then:

- It seals with the key that the server's present `GET /v2/keys` holds for that number, in an entry that counts. An entry with a `previousEpoch` goes before the one the device got when it was added. In an entry with two keys of its own number, the last one counts. Where the server holds none for that number, the device uses the one it took last.
- It opens envelopes with each key it holds under that number, until one fits.

### Worked example

Made-up inputs: `baseKey` is the bytes 00 to 1f, the vault key of epoch 1 the bytes 20 to 3f, the nonce the bytes 40 to 4b. `vaultId` is `a0a1a2a3a4a5a6a7a8a9aaabacadaeaf`.

| | |
|---|---|
| Internal name | `demo.Api_Key::shop` |
| `itemId` | `37dc741c2aea6e3f954ad083acbc76d7d070c0abe9a71a6475f5c52075b2f143` |
| Notes | `usedBy` is `["web", "worker"]`, `rotationDays` is 90, `status` is `keep`, the others are missing |

Normal form, each line ending with a line feed:

```
name:12:demo.Api_Key
project:4:shop
value:10:made-up-01
usedBy:3:web
usedBy:6:worker
rotationDays:2:90
```

| | |
|---|---|
| `base` | `f3aa4739e5a7db557894a1e08d86dc8a5ccd7369b7bfb9730f003b7fe948f1f5` |
| `valueBase` | `dc51db5399d739b3616890ecbd3e9456f30386da3737bdb23f13c0a18b292d15` |
| `base` of the removal | `2a50ac0e1db8d65e456f0bed1592888b75489c2162963bf9585c9169f0eaeb16` |

The payload, encrypted without the line feed at its end:

```json
{"format":2,"kind":"item","itemId":"37dc741c2aea6e3f954ad083acbc76d7d070c0abe9a71a6475f5c52075b2f143","recordId":"e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1","name":"demo.Api_Key","project":"shop","value":"made-up-01","deleted":false,"notes":{"purpose":null,"usedBy":["web","worker"],"owner":null,"rotationDays":90,"status":"keep","oldName":null},"lastRotated":"2030-01-05T09:29:00Z","changedAt":"2030-01-05T09:29:00Z","changedBy":"d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1","settles":[]}
```

With `revision` 1 and `keyEpoch` 1 it gives the envelope shown under "Envelope".

## Item routes

### `GET /v2/items`

The current envelope of every item, tombstones included. The server cannot tell which ones are tombstones. No request body.

Answer 200, one stored envelope for each item, all in one answer:

```json
{ "items": [ { "itemId": "37dc741c2aea6e3f954ad083acbc76d7d070c0abe9a71a6475f5c52075b2f143", "revision": 1, "keyEpoch": 1, "nonce": "QEFCQ0RFRkdISUpL", "tag": "k5m6wl5ZCmdjk8U3gItslA==", "ciphertext": "uXbb7iIbpH9wCGIE...", "deviceId": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "updatedAt": "2030-01-05T09:30:01Z" } ] }
```

Statuses: 200, 401, 429, 500, 503.

### `PUT /v2/items/:itemId`

Stores a new revision. The body holds `envelope`, `expectedRevision`, which is the revision the server has or 0 for none, and, when needed, `alsoKeep`, a list of kept envelopes of the same item.

```json
{
  "expectedRevision": 0,
  "envelope": { "itemId": "37dc741c2aea6e3f954ad083acbc76d7d070c0abe9a71a6475f5c52075b2f143", "revision": 1, "keyEpoch": 1, "nonce": "QEFCQ0RFRkdISUpL", "tag": "k5m6wl5ZCmdjk8U3gItslA==", "ciphertext": "uXbb7iIbpH9wCGIE..." },
  "alsoKeep": [ { "itemId": "37dc741c2aea6e3f954ad083acbc76d7d070c0abe9a71a6475f5c52075b2f143", "revision": 0, "keyEpoch": 1, "nonce": "UFFSU1RVVldYWVpb", "tag": "iTSGB5NxC2YNFXJUErUzGQ==", "ciphertext": "yoLOfUNCFnkWNTg2..." } ]
}
```

The server accepts when the stored revision equals `expectedRevision` and the revision of `envelope` is above it by at most 1,000,000. Gaps are allowed. In one transaction it makes `envelope` the current one and adds it and every envelope of `alsoKeep` to the history. An envelope in `alsoKeep` with another revision than 0, or an `envelope` whose revision is not above `expectedRevision` or is more than 1,000,000 above it, is a 400.

Answer 200: `{ "revision": 1, "updatedAt": "2030-01-05T09:30:01Z" }`

Answer 409, with the envelope the server has, or null where it has none:

```json
{ "error": "conflict", "stored": { "itemId": "37dc741c2aea6e3f954ad083acbc76d7d070c0abe9a71a6475f5c52075b2f143", "revision": 1, "keyEpoch": 1, "nonce": "QEFCQ0RFRkdISUpL", "tag": "k5m6wl5ZCmdjk8U3gItslA==", "ciphertext": "uXbb7iIbpH9wCGIE...", "deviceId": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "updatedAt": "2030-01-05T09:30:01Z" } }
```

Statuses: 200, 400, 401, 403, 409, 413, 429, 500, 503.

### `GET /v2/items/:itemId/history`

Every envelope ever stored for the item, the current one included: revisions, kept envelopes, and the conflict envelopes of revoked devices. Each has its `entry` number. Entry numbers only grow, over all items together, and the list is in their order. No request body. An item the server does not know gives an empty list.

Answer 200:

```json
{ "entries": [ { "entry": 41, "envelope": { "itemId": "37dc741c2aea6e3f954ad083acbc76d7d070c0abe9a71a6475f5c52075b2f143", "revision": 1, "keyEpoch": 1, "nonce": "QEFCQ0RFRkdISUpL", "tag": "k5m6wl5ZCmdjk8U3gItslA==", "ciphertext": "uXbb7iIbpH9wCGIE...", "deviceId": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "updatedAt": "2030-01-05T09:30:01Z" } } ] }
```

Statuses: 200, 400, 401, 429, 500, 503.

### `POST /v2/items/:itemId/kept`

Adds kept envelopes to the history and changes no current revision. The server need not know the item. Sending a content twice stores two entries, which does no harm.

```json
{ "envelopes": [ { "itemId": "37dc741c2aea6e3f954ad083acbc76d7d070c0abe9a71a6475f5c52075b2f143", "revision": 0, "keyEpoch": 1, "nonce": "UFFSU1RVVldYWVpb", "tag": "iTSGB5NxC2YNFXJUErUzGQ==", "ciphertext": "yoLOfUNCFnkWNTg2..." } ] }
```

Answer 200, in the order of the request: `{ "entries": [ 42 ] }`

Statuses: 200, 400, 401, 403, 413, 429, 500, 503.

## Device routes

### `GET /v2/health`

Tells that the server runs, and nothing else. No request body.

Answer 200: `{ "ok": true }`

Statuses: 200, 500.

### `POST /v2/first`

Adds the first device. It needs the admin token. The device makes the vault ID, `baseKey`, the vault key of epoch 1, its token, its `age` key pair, its signing key pair and its own `deviceId`.

```json
{
  "vaultId": "a0a1a2a3a4a5a6a7a8a9aaabacadaeaf",
  "device": { "deviceId": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "name": "device-one", "publicKey": "age1madeupkeyofdeviceone", "signingKey": "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEAaE6FnSIj3NCLaEFUP87Mqq1jhUPUwzl439ra35n3Mi5chYU/GH+S+xIHaYdBahV35arANl1ksR7ILj+PsE8rg==", "approvedBy": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "signature": "KgtYfcy8NgRJoFxN/WHV+cbS+qPYJSV8Dz6koXRza83LnIvl9BSWxlsA3ueHCLG2Hv56dObRKbygZ9dqqgdT1A==" },
  "tokenHash": "c57cc3b55d39f9a6f772f508e3821e0a280822352c0d0f0d259fba63b74da9a0",
  "wrappedKeys": "bWFkZS11cCBhZ2UgZmlsZSAx"
}
```

`approvedBy` is the device's own ID, and `signature` is the one under "Device records", made by the device itself. The wrapped keys are those of epoch 1.

Answer 200: `{ "deviceId": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1" }`

Answer 409: `{ "error": "conflict" }`, as soon as the server holds any device record, active or revoked, whatever the token.

Statuses: 200, 400, 401, 409, 413, 429, 500, 503.

### `POST /v2/invites`

Announces an invite. The server stores the ID, the time and the device. The secret of the code is never sent.

```json
{ "inviteId": "08352beb8e2c2e15770b23fa66cb9c17" }
```

Answer 200: `{ "expiresAt": "2030-01-05T09:40:00Z" }`. Answer 409: the ID was used before.

Statuses: 200, 400, 401, 409, 413, 429, 500, 503.

### `POST /v2/join`

A new device asks to join.

```json
{
  "inviteId": "08352beb8e2c2e15770b23fa66cb9c17",
  "name": "device-two",
  "publicKey": "age1madeupkeyofdevicetwo",
  "signingKey": "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE7wCvG7SB83RKHbmjIRVAingq4AxEU8u2K1vrLRRN6s3XHsSp0HUDd8QKSNT+HuyYEuYhVutaTXHF7xkxoqMbxQ==",
  "tokenHash": "9d7032a81a4759803fd46d974e594bcd4f7a3b8a5c07270e58e9e12c14fd4cf0",
  "hmac": "138a24009f189d9f23c02268a99f7b260d8db61fad25e5072905a91161412857"
}
```

Answer 200: `{ "state": "waiting" }`. Answer 404: the invite is unknown, expired or already used, without saying which.

Statuses: 200, 400, 404, 413, 429, 500, 503.

### `GET /v2/join/:id`

The new device waits for its key. `:id` is the invite ID. No request body.

Answer 200 while the invite lives, one of:

```json
{ "state": "open" }
```

```json
{ "state": "waiting" }
```

```json
{
  "state": "approved",
  "vaultId": "a0a1a2a3a4a5a6a7a8a9aaabacadaeaf",
  "deviceId": "d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2",
  "approvedBy": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1",
  "keyEpoch": 1,
  "wrappedKeys": "bWFkZS11cCBhZ2UgZmlsZSAy",
  "hmac": "4b0c2a83c12d4fc9293191d3e089636103f01658acc05f3e980f09c2219e752b"
}
```

`open` means that no device has used the invite yet. Answer 404: the invite is unknown or expired.

Statuses: 200, 404, 429, 500, 503.

### `GET /v2/joins`

The waiting joins of live invites that the calling device made. No request body.

Answer 200:

```json
{ "joins": [ { "inviteId": "08352beb8e2c2e15770b23fa66cb9c17", "name": "device-two", "publicKey": "age1madeupkeyofdevicetwo",
  "signingKey": "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE7wCvG7SB83RKHbmjIRVAingq4AxEU8u2K1vrLRRN6s3XHsSp0HUDd8QKSNT+HuyYEuYhVutaTXHF7xkxoqMbxQ==",
  "tokenHash": "9d7032a81a4759803fd46d974e594bcd4f7a3b8a5c07270e58e9e12c14fd4cf0", "hmac": "138a24009f189d9f23c02268a99f7b260d8db61fad25e5072905a91161412857", "askedAt": "2030-01-05T09:31:00Z" } ] }
```

Statuses: 200, 401, 429, 500, 503.

### `POST /v2/joins/:id/approve`

Lets the waiting device in. `:id` is the invite ID, and only the device that made the invite may approve. The approving device makes the new device's ID.

```json
{
  "device": { "deviceId": "d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2", "name": "device-two", "publicKey": "age1madeupkeyofdevicetwo", "signingKey": "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE7wCvG7SB83RKHbmjIRVAingq4AxEU8u2K1vrLRRN6s3XHsSp0HUDd8QKSNT+HuyYEuYhVutaTXHF7xkxoqMbxQ==", "approvedBy": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "signature": "kVL2Fdw/IDFTct50s6izGGZbXmIPtGOEcy9Bn8TXnSOiz+La81YKv2OhjcVD2bIk/2p7WAELqsMUteSEBzpjJQ==" },
  "keyEpoch": 1,
  "wrappedKeys": "bWFkZS11cCBhZ2UgZmlsZSAy",
  "hmac": "4b0c2a83c12d4fc9293191d3e089636103f01658acc05f3e980f09c2219e752b"
}
```

`signature` is the one under "Device records". `hmac` belongs to the approval, see "Joining". In one transaction the server stores the device record with the token hash of the join, and the wrapped keys. Name and both public keys must equal those of the join, and `approvedBy` must be the caller, else 400.

Answer 200: `{ "deviceId": "d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2" }`

Answer 403: another device made the invite. Answer 404: no live invite with a join has this ID. Answer 409: the join is approved already.

`keyEpoch` is the epoch that the approving device seals with. The server does not compare it with its newest epoch, and an approval does not change what the newest epoch is. When another device adds an epoch at the same moment, the new device may get no key for it. It then skips the items sealed with that epoch and names them. It gets the key with the next epoch that a device holding it makes, or when it leaves and joins again.

Statuses: 200, 400, 401, 403, 404, 409, 413, 429, 500, 503.

### `GET /v2/devices`

Every device record, revoked ones included. No request body.

Answer 200:

```json
{ "devices": [ { "deviceId": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "name": "device-one", "publicKey": "age1madeupkeyofdeviceone", "signingKey": "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEAaE6FnSIj3NCLaEFUP87Mqq1jhUPUwzl439ra35n3Mi5chYU/GH+S+xIHaYdBahV35arANl1ksR7ILj+PsE8rg==", "approvedBy": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "signature": "KgtYfcy8NgRJoFxN/WHV+cbS+qPYJSV8Dz6koXRza83LnIvl9BSWxlsA3ueHCLG2Hv56dObRKbygZ9dqqgdT1A==", "addedAt": "2030-01-05T09:00:00Z", "revokedAt": null, "revokedBy": null, "revokeSignature": null } ] }
```

`revokedAt`, `revokedBy` and `revokeSignature` are null for an active device. The last two are also null for a device that was revoked on the database file. Statuses: 200, 401, 429, 500, 503.

### `POST /v2/devices/:id/revoke`

Revokes a device as "Revoking" says. The server stores the caller as `revokedBy`, and `signature` as `revokeSignature`.

```json
{ "signature": "gM1V/h6oWBaiz7bMWzyVq4ypwlhkpZKfZwyFsv5V59ZHZJzhgCx7elAGBgLzmLmFcFZPqjB8YxGjqqILQuhTjw==" }
```

Answer 200: `{ "revokedAt": "2030-01-06T08:00:00Z" }`. For a device that is revoked already, nothing is stored and the answer is the same with the first time. Answer 404: no device has this ID.

Statuses: 200, 400, 401, 404, 413, 429, 500, 503.

### `GET /v2/keys`

The wrapped keys of the calling device, by rising epoch, and the newest epoch of the server. That is the highest one that `POST /v2/first` or `POST /v2/keys` stored, whether or not it counts on any device. No request body.

Answer 200:

```json
{ "newestEpoch": 2, "keys": [
  { "epoch": 1, "previousEpoch": null, "madeBy": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "wrappedKeys": "bWFkZS11cCBhZ2UgZmlsZSAy", "signature": null },
  { "epoch": 2, "previousEpoch": 1, "madeBy": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "wrappedKeys": "bWFkZS11cCBhZ2UgZmlsZSAz", "signature": "+ZW9l5mENxiRcgctW0M9MLbux2l3hY8j1XEy4A9Tp8BX3QuhY+xBs3uy5SW6mAVrtDWndFa7kts8491xQfVGlg==" }
] }
```

An entry with `previousEpoch` null is the one the device got when it was added, and it takes nothing from it here. Its `epoch` is the `keyEpoch` of the approval, 1 for a first device, its `madeBy` is the device that wrapped it, and its `signature` is null. An entry of `POST /v2/keys` with the same number stands beside it. In such an entry `madeBy` is the device that sent it, by its token. Statuses: 200, 401, 429, 500, 503.

### `POST /v2/keys`

Adds a key epoch, with wrapped keys for every active device, the caller included.

```json
{ "epoch": 2, "previousEpoch": 1, "keys": [
  { "deviceId": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "wrappedKeys": "bWFkZS11cCBhZ2UgZmlsZSA0", "signature": "uerOvrl3xxtPWPTxkrjsuoT7IM8Uh7HZqU47bHlnHTfga+PE1FZfck3FCmfQOkRMglDZE7GBuTpODOkMiTlOuQ==" },
  { "deviceId": "d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2", "wrappedKeys": "bWFkZS11cCBhZ2UgZmlsZSAz", "signature": "+ZW9l5mENxiRcgctW0M9MLbux2l3hY8j1XEy4A9Tp8BX3QuhY+xBs3uy5SW6mAVrtDWndFa7kts8491xQfVGlg==" }
] }
```

`previousEpoch` serves only the compare of the server. `signature` is the one under "Key epochs".

Answer 200: `{ "newestEpoch": 2 }`. An `epoch` that is not above `previousEpoch` or is more than 1,000 above it is a 400.

Answer 409: `previousEpoch` is not the newest epoch of the server, or the devices named are not exactly the active ones. It names the newest epoch: `{ "error": "conflict", "newestEpoch": 1 }`. The device then reads `GET /v2/keys` and `GET /v2/devices` again.

Statuses: 200, 400, 401, 409, 413, 429, 500, 503.

## Health and conflict routes

### `PUT /v2/devices/:id/health`

Replaces the calling device's own health report.

```json
{
  "deviceId": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1",
  "name": "device-one",
  "at": "2030-01-05T09:35:00Z",
  "recoveryFingerprint": "0011223344556677",
  "checks": [ { "name": "backup", "level": "ok", "since": "2030-01-04T02:00:00Z", "text": "the newest backup was opened and compared" } ]
}
```

`level` is `ok`, `note` or `bad`. The server can read this report, so no text in it holds a value, or the name or project of a secret. `recoveryFingerprint` is null on a device without a recovery key.

Answer 200: `{ "ok": true }`. Answer 403: the ID in the path is not the caller's.

Statuses: 200, 400, 401, 403, 413, 429, 500, 503.

### `GET /v2/status`

The last report of each active device that has sent one, and the health file of the machine the server runs on. `server` is null when that file is missing or unreadable. No request body.

Answer 200:

```json
{
  "devices": [ { "deviceId": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "name": "device-one", "at": "2030-01-05T09:35:00Z",
    "recoveryFingerprint": "0011223344556677", "checks": [] } ],
  "server": { "at": "2030-01-05T09:34:00Z", "checks": [ { "name": "server", "level": "ok", "since": "2030-01-05T09:00:00Z", "text": "answers" } ] }
}
```

Statuses: 200, 401, 429, 500, 503.

### `PUT /v2/conflicts/:itemId`

Stores the calling device's own open conflict for the item, in place of the one it stored before. The body holds one conflict envelope. The server sees the item ID and the device, and neither name nor choices.

```json
{ "envelope": { "itemId": "37dc741c2aea6e3f954ad083acbc76d7d070c0abe9a71a6475f5c52075b2f143", "revision": 0, "keyEpoch": 1, "nonce": "cHFyc3R1dnd4eXp7", "tag": "HL0NBkjcODC8zM9Ve7fYeQ==", "ciphertext": "ElwEBKXFpioKIRJs..." } }
```

Answer 200: `{ "ok": true }`. Answer 403: the envelope names another device.

Statuses: 200, 400, 401, 403, 413, 429, 500, 503.

### `DELETE /v2/conflicts/:itemId`

Clears the calling device's own conflict for the item. The token says whose, so no request can clear the conflict of another device. A `deviceId` in the query that is not the caller's is a 403. No request body.

Answer 200: `{ "ok": true }`, also when there was none.

Statuses: 200, 400, 401, 403, 429, 500, 503.

### `GET /v2/conflicts`

The open conflicts of all active devices. No request body.

Answer 200:

```json
{ "conflicts": [ { "itemId": "37dc741c2aea6e3f954ad083acbc76d7d070c0abe9a71a6475f5c52075b2f143", "deviceId": "d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2",
  "envelope": { "itemId": "37dc741c2aea6e3f954ad083acbc76d7d070c0abe9a71a6475f5c52075b2f143", "revision": 0, "keyEpoch": 1, "nonce": "cHFyc3R1dnd4eXp7", "tag": "HL0NBkjcODC8zM9Ve7fYeQ==", "ciphertext": "ElwEBKXFpioKIRJs...", "deviceId": "d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2", "updatedAt": "2030-01-05T09:30:01Z" } } ] }
```

Statuses: 200, 401, 429, 500, 503.

## Joining

An invite code is 16 random bytes in hex, on one line. It lives for 10 minutes by the server's clock and works once. HKDF splits it. Its input is the 16 bytes, not their hex text:

| Part | `info` | Output | Who sees it |
|---|---|---|---|
| `inviteId` | `strongbox-sync/2 invite-id` | 16 bytes, in hex | The server |
| Invite secret | `strongbox-sync/2 invite-secret` | 32 bytes | Only the two devices |

The examples in this file use the invite code `c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0`. It gives the `inviteId` `08352beb8e2c2e15770b23fa66cb9c17` and the invite secret `71abfa33b9a98c3aecbfb6fb650cf5812b1f040a8b6050e728d30cfee9ec045b` (in hex).

1. A joined device makes the code and sends `inviteId` with `POST /v2/invites`. A person or a pipe carries the code to the new device.
2. The new device makes its token, its `age` key pair and its signing key pair. It sends `POST /v2/join` with an HMAC, keyed with the invite secret, over
   `strongbox-sync/2|join|<inviteId>|<name>|<publicKey>|<signingKey>|<tokenHash>`.
3. The inviting device finds the join in `GET /v2/joins` and checks this HMAC. When it does not fit, it sends no key. When it fits, the device reads the keys and the devices as in each run, see "Key epochs". An epoch that does not count stops no approval. Where the device may not seal with the epoch it has, it makes a new one first. Then it makes a device ID, signs the device record, wraps its keys and its list of devices to the public key, and approves with an HMAC, keyed with the invite secret, over
   `strongbox-sync/2|approve|<vaultId>|<inviteId>|<deviceId>|<approvedBy>|<publicKey>|<signingKey>|<tokenHash>|<keyEpoch>|<hex SHA-256 of the age file>`.
4. The new device gets `approved` from `GET /v2/join/:id`. It checks this HMAC with its own public keys and token hash before it opens the file. The vault ID inside must equal the one outside, `keys` must hold a key for `keyEpoch`, and `devices` must hold the approving device and, under the ID given, the new device with its own two public keys. Only then does it keep anything. That epoch counts on it, and `devices` becomes its list of devices.

A join that is not finished when the invite expires leaves nothing on the new device, and a new invite starts over. If it was approved already, its record is in the list of devices and is revoked there.

## The list of devices

Every device keeps its own list of devices: ID, both public keys, approver, and whether the device is revoked. **The list, and not the server, says whom to trust.** The first device starts it with itself. Every other device gets it with its approval, inside the file that the HMAC with the invite secret covers.

- An ID on the list never gets another key. What a device sends to another one is encrypted to the `publicKey` on the list.
- A device marks an ID as revoked when the server says so, which is a `revokedAt` in `GET /v2/devices`, or when the record holds the signed revocation of a device that is on the list and not revoked. It never takes the mark back, whatever the server says later.
- An ID that is not on the list and that the server shows as revoked goes on the list as revoked, so its record never passes later.
- A device that is on the list and that the server does not name stays as it is. Absence is no revocation.

## Device records

Each record is signed by the device that approved it. The first device signs its own. `signature` goes over

`strongbox-sync/2|device|<vaultId>|<deviceId>|<name>|<publicKey>|<signingKey>|<approvedBy>`

The server keeps the record as it was sent. A device looks at the records after it has marked the revoked ones, an approver before the devices it approved:

- **A record of an ID on the list** passes when both keys and the approver equal those on the list and the signature is right.
- **A new record** passes when its approver is on the list and not revoked, and the signature is right with the signing key that the list holds for that approver. The device then goes on the list. A new record that names itself as approver never passes.

An active device whose record does not pass, or that the list marks as revoked, is named. It gets no keys and is to be revoked.

## Revoking

Any joined device can revoke another one.

1. The revoking device signs
   `strongbox-sync/2|revoke|<vaultId>|<deviceId>|<revokedBy>`, where `deviceId` is the device to be revoked and `revokedBy` the revoking one, and sends `POST /v2/devices/:id/revoke`. Within one transaction the server stops the token, stores who revoked it with the signature, deletes the device's health report and moves its open conflict envelopes into the history of their items. So a device that is gone leaves no report and no open conflict, and its choices stay readable to the others. The same can be done on the server's database file while the server is stopped, without a signature.
2. The revoking device marks the ID on its list. It shows which devices the revoked one approved and offers to revoke them too, before the next step. The same goes for each of those.
3. It makes a new key epoch, also when the token was stopped before. The revocation is complete when that epoch is stored. After a stop in between, revoking the same device again does the rest.

The revoked device keeps what it has already read, so the secrets it could read are to be changed where they are used.

## Key epochs

A key epoch is signed by its maker, once for each receiver, over

`strongbox-sync/2|epoch|<vaultId>|<epoch>|<madeBy>|<deviceId>|<hex SHA-256 of the age file>`

where `deviceId` is the receiver.

**Reading.** In each run, before it seals anything, a device reads `GET /v2/keys` and then `GET /v2/devices`, in this order, so that the maker of an epoch is known when the epoch is looked at. It brings its list of devices up to date and then goes through the entries by rising epoch. An epoch **counts** on a device when the device made it, got it with its approval, or finds all of this in an entry that it did not take before:

- `madeBy` is on its list and not revoked now, and the signature is right with the signing key that the list holds for `madeBy`.
- The file opens, `vaultId` and `baseKey` inside equal its own, and `keys` holds a key for this epoch with this `madeBy`.

Anything else is ignored and named. It does not keep the device from using the entries after it, and it is looked at again in the next run. An epoch that counted once stays usable for opening envelopes, also when its maker is revoked later. The other vault keys in such a file, as far as the device lacks them, serve only for opening envelopes.

**Making.** A device makes a new epoch when it revokes another device, and when "Which key" under "Envelope" asks for one:

1. It reads keys and devices as above.
2. It wraps its keys for every active device. When one of them is to be revoked, it names it and makes no epoch, because the server refuses an epoch that leaves out an active device. A person revokes that device first.
3. The number is one above the higher of its own highest epoch that counts and the newest epoch of the server. Numbers in envelopes, or in epochs that do not count, are not looked at otherwise. `previousEpoch` is the newest epoch of the server, also when that one does not count.
4. When that number is more than 1,000 above the newest epoch of the server, which a restored database can cause, the device first adds epochs in steps of 1,000, made like any other, until the number is in reach.
5. After a 409 it reads again. A device that revokes starts over with its own epoch. A device that needed an epoch to seal uses one that another device made meanwhile, when it counts and its maker is not revoked.

So a key epoch that counts nowhere, which any valid token can store, uses up a number and stops neither a later epoch nor a join.

New envelopes use the new epoch. What is stored stays as it is: a new epoch makes no new revisions.

## Revisions and history

- **Order.** The revision of a new envelope is one above the higher of the stored revision and the highest one that this device ever saw for the item. Only envelopes that the device could open count as seen. The stored revision counts even when its envelope does not open.
- **Steps.** A restored server can be so far behind that this revision is more than 1,000,000 above the stored one. Then the device goes up in steps of 1,000,000, each an ordinary `PUT` with `expectedRevision` set to the step before, until the revision is in reach. Every step is a revision of kind `item` with the content of the record. The steps before the last have `recordId` null. The first one alone carries `settles` and `alsoKeep`, and the last one alone carries the `recordId`. After a stop or a 409 between steps, the table under "What a device sends" is asked again, as always. When the server still has the content of a step, a set or a removal is `equal` there.
- **Compare and store.** The server compares `expectedRevision` and stores in one transaction. Of several writers with the same `expectedRevision`, one wins. Within one database no revision number of an item is used twice, also after a removal, because a removal is a revision like any other.
- **History.** No envelope in the history is ever changed or deleted by a request. A reader opens each as its own kind. The choices of a conflict envelope count as known values, and settle nothing.
- **Lost answers.** A device that finds the `recordId` of its own change in a revision (kind `item`) of the item's history counts the change as accepted. It never sends it again, whatever is current by now. A device that got no answer from `POST /v2/join` asks `GET /v2/join/:id`: `open` means send again. After `POST /v2/first` it asks `GET /v2/keys` with its new token: 200 means that it was added. A 409 for a repeated approval or a repeated `POST /v2/keys` can mean that the first one was stored: the device finds its own device ID in `GET /v2/devices`, or its own `signature` in `GET /v2/keys`. For an invite whose answer was lost, it makes a new code. All other requests can be sent again as they are.
- **Keeping the loser.** `alsoKeep` puts values that would otherwise be lost into the history, in the same transaction as the revision that takes their place.
- **Keeping what was found.** A content whose value is known and whose notes alone are unknown goes into the history by itself, with `POST /v2/items/:itemId/kept`, before the device writes over it. It opens no conflict.

## What a device sends

**Only recorded changes become revisions.** Each change on a device is a change record with an ID, made before the vault is written. The vault itself is never a source of revisions: a value that changed or vanished without a record is not sent as one. The oldest open record of an item goes first. All items of the vault are synced but `tools.StrongboxSelfTest`.

**Every run compares every item.** A device fetches all envelopes, and the history of each item that is not as last seen, has an open record or conflict, or is held on the device otherwise than the server has it.

For each item a device remembers the revision and `tag` it last saw, the highest revision it ever saw in an envelope that it could open, and the `base` and `valueBase` of every revision it took or sent, with their revision and `tag`. An item whose current envelope does not open is skipped before this point, and its records wait. The states of the server, first match wins:

- **Rewound:** the server's revision is below the one this device last saw, or the server's history does not hold that one with the same `tag`. That covers a lower revision, the same number with other content, an item that is gone, and a restored server that has since moved past the number.
- **Nothing:** no envelope, and this device never saw one.
- **As last seen**, **newer value**, **newer tombstone**.

A record is a set, a removal or a **pick**, which decides a conflict. It is based on the revision last seen when it was made. A record that follows another open one of the same item counts as based on the last seen. A record that was accepted is handled before this table is asked: its revision becomes the last seen, but never a lower one than before.

| Record | Nothing | As last seen | Newer value | Newer tombstone | Rewound |
|---|---|---|---|---|---|
| none | `none` | `none` | `take` | `take` | same content: `equal`; else `conflict` |
| set, based on the last seen | `send` | `send` | same content: `equal`; else `conflict` | `conflict` | same content: `equal`; else `conflict` |
| set, based on an older one | `conflict` | same content: `equal`; else `conflict` | same content: `equal`; else `conflict` | `conflict` | same content: `equal`; else `conflict` |
| remove, based on the last seen | `equal` | a value: `send`; a tombstone: `equal` | `conflict` | `equal` | a value: `conflict`; else `equal` |
| remove, based on an older one | `equal` | a value: `conflict`; a tombstone: `equal` | `conflict` | `equal` | a value: `conflict`; else `equal` |
| pick, based on the last seen | `send` | `send` | `ask-again` | `ask-again` | `ask-again` |
| pick, based on an older one | `ask-again` | `ask-again` | `ask-again` | `ask-again` | `ask-again` |

| Action | Meaning |
|---|---|
| `none` | Nothing is sent, and nothing new is taken |
| `take` | The server's revision becomes the last seen, and its content goes to the device |
| `send` | `PUT` with the next revision. A 409 is an ordinary answer: the table is asked again with the envelope it holds |
| `equal` | Both sides agree. The server's revision becomes the last seen, and nothing is sent. Where the server has nothing, the last seen becomes 0 |
| `conflict` | Both contents are kept, and a person picks. On a rewound item the server's revision then becomes the last seen |
| `ask-again` | The pick is not sent. Its values stay an open conflict, and the person is asked again |

- While an item has an open conflict, a set or a removal joins it and is not sent.
- Without a record, "same content" for a rewound item compares the server with what the device holds. Where the device holds no value, that is a removal if it last saw a tombstone. If the device merely lost the item, the server's value is put back.
- A content that is missing, in a vault or in an answer, is never taken for a removal. Only a tombstone removes.

**Known contents.** A content is known when it stands among the revisions this device took or sent, in the server's history, in an open record or in the item's open conflict. Its value is known when its `valueBase` stands there. When an item was rewound, the device first drops from its own list every revision that the server's history no longer holds with that `tag`.

**What goes along.** Before a record is dropped or a content is written over, each value in it is known apart from that record, or is kept in a conflict. Therefore:

- A record remembers what the device held before the change. If that is not known otherwise, it goes along in `alsoKeep`.
- An unknown value that was written past Strongbox is not sent as a revision. It becomes an open conflict.
- A known value with unknown notes goes into the history by itself, as a kept envelope.

## Conflicts

A device stores each of its open conflicts with `PUT /v2/conflicts/:itemId` and clears it with `DELETE` once it is closed. After each run the server's list equals the device's own.

Any device can settle the conflict of any other. The pick is an ordinary change: a new revision with the chosen content, a removal included. Its `settles` holds the `base` of every choice the person saw, the chosen one included, and `alsoKeep` holds the other choices. A removal holds no value and need not be kept.

A device closes a kept value when it equals the server's content, or when its `base` stands in `settles` of a revision above the one up to which the device has looked for picks. Only `settles` in payloads of kind `item` counts. That mark starts at the server's revision when the conflict opens, 0 where the server has nothing. After each comparison it becomes the server's revision. For a rewound item it starts at the highest revision this device saw that the server's history still holds, 0 for none, also when the conflict was open before. When no kept value is left, the conflict is closed. So one pick closes a conflict on every device that held the same values, also when the item changed again after it.

### An envelope that does not open

Any valid token can store an envelope that no device can open, and it stays the current one after the token is revoked. A person decides what takes its place:

- The device's list of conflicts shows the item as unreadable on the server when the envelope's epoch is one that the device holds, or one for which `GET /v2/keys` has no entry that counts. When there is such an entry, the device takes the key first and tries again.
- The list says that the server's value could not be read and may be newer than this device's, and gives the date of this device's value, its `lastRotated`. The device may merely lack the key. Devices that could open the newer value take a pick like any other newer value, without a question.
- The choice is the value that this device holds. Where it holds none, the choice is a removal if it last saw a tombstone, and else this device offers no choice.
- A pick writes that content as an ordinary revision, with `expectedRevision` set to the unreadable revision. The table under "What a device sends" is not asked for it. After a 409 nothing is stored and the person is asked again. The unreadable envelope stays in the history, so a device that has its key can still open it there.
- Without a pick nothing is sent.
- Each device finds this by itself. It is not stored as a conflict envelope.

## Joining and leaving a vault with content

A device that has joined makes a record based on nothing for each item in its vault that has no open record, and the table above does the rest: the same content is `equal`, and another content or a tombstone is a `conflict`. So an item that was removed while a device was away is never sent again by itself.

A device that leaves asks the server nothing. It keeps its vault, its open records, which are then based on nothing, and its conflicts. The server's content in such a conflict becomes one of the kept values. The mark up to which the device has looked for picks is cleared. Its token, its keys and its list of devices serve no longer. A cleared mark closes nothing by picks, and the first comparison after joining sets it to the server's revision. A new join gives a new device ID, new key pairs and a new list. The old device record stays active until it is revoked. When the device joins another vault, its items have other IDs there.

## A restored database

- **Items.** Each device notices for each item by itself that the server was rewound. Nothing is sent or taken by that alone: equal contents stay as they are, and others become a conflict.
- **Devices.** A restored database holds the device records of its time. The token of a device that was revoked since then works again until the device is revoked again. That is done before the server can be reached from outside. It changes nothing on the lists: devices that heard of the revocation name that device, wrap no key for it and ignore its epochs. A device added since then is unknown, gets 401, and leaves and joins again.
- **Keys.** The database can lack the newest key epoch. A device seals with its highest epoch that counts all the same, and a new epoch gets a number above that. A device that never got this key skips the items sealed with it and names them. It gets the key with the next epoch that a device holding it makes, or when it leaves and joins again through such a device.

## What the protocol guarantees, and by which rule

| Guarantee | Rule |
|---|---|
| A value cannot be passed off as another item, revision or vault | "Envelope", associated data |
| An older state of the server replaces nothing on a device that saw a newer one | "What a device sends", rewound |
| A change that was not sent yet is not overwritten | "What a device sends", the table and known contents |
| A removal is remembered, and no revision number is used twice | "Revisions and history", compare and store |
| One device can be shut out without the others | "Transport and sign-in", device token; "Revoking"; "Key epochs", also after an epoch that counts nowhere |
| A device record, a signed revocation or a key epoch comes from the device it names | "The list of devices", "Device records", "Key epochs" |
| The server and the proxy cannot read names, projects or values | "Item ID", "Envelope" |
| Stored data offers no passphrase to guess, because every key is random | "Keys" |
| Every item is synced, without being marked | "What a device sends", every run compares every item |
| The admin token stands in no log and no file of the server | "Transport and sign-in", admin token |

## Limits

- The server, or someone who controls it or the proxy, can still withhold news, show a brand-new device an old state, and refuse service.
- They see item IDs, sizes, times, revision numbers, which device wrote what, device names, public keys and health reports. The size of a value stays visible.
- The proxy sees device tokens and could use them until the devices are revoked. A token cannot open an envelope.
- A stolen token by itself can do this until it is revoked:
  - Store envelopes that do not open and key epochs that count nowhere. Devices name them. A person's pick replaces such an envelope, and a later key epoch passes over such an epoch.
  - Revoke devices, because devices believe the server about a revocation without a signature. A device revoked that way leaves and joins again through one that is still active. When it has revoked every other device, its own token is stopped with `-RevokeDevice` on the server, which works on the database file while the server is stopped. The others then leave and join a new vault, on a new database.
  - Add a device, whose own token goes on working after the stolen one is revoked. That device gets no vault key and its record does not pass. Every device names it, and it has to be revoked before a new key epoch can be made.
- A stolen device, with its token and its keys, can do everything until it is revoked: read, change, approve devices, make key epochs and revoke the others. The devices it approved are shown when it is revoked.
- Two devices that revoke each other both lose their tokens. When no other device is left, that takes a new vault on a new database, and a device that should stay out is stopped with `-RevokeDevice`.
- A device that slept through a revocation, or from which the server withholds it, goes on trusting the revoked device until it hears of it.
- A device that first hears of a new device after the approver was revoked does not trust the new one. That one is revoked, and leaves and joins again.
- A revoked device keeps the keys and values it had. With the token of another device, or together with whoever controls the server, it can still store envelopes sealed with an old vault key. They open, and devices take them like any other change. It can make no device record, no signed revocation and no key epoch that counts on a device that heard of its revocation.
- Until the epoch that completes a revocation is stored and read, devices seal with a key that the revoked device holds. It cannot fetch those envelopes with its own token.
- `CF-Connecting-IP` is believed as it comes, because only the proxy and programs on the same machine can reach the server. Such a program can get around the count of failed sign-ins.
