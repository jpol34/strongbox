# Strongbox sync protocol 2

This is the contract between a Strongbox device and the sync server in `server/`. Both are built from this file. The server stores encrypted envelopes, device records and wrapped keys. It holds no key it could use, and it learns neither the name, the project nor the value of a secret.

An **item** is one secret with its notes. A **device** is one machine that joined the server. A **vault** is the set of items that the devices of one server share. A **revision** is one accepted state of an item, a removal included.

## Conventions

- Every route lies under `/v2`. Bodies are JSON in UTF-8, with `Content-Type: application/json`. A reader ignores fields it does not know.
- `<...>` stands for a value. In text that goes into an HMAC, a signature or associated data, numbers are decimal without leading zeros.
- The examples hold made-up values. A ciphertext that ends in `...` is shortened; one envelope of each kind stands in full, under "Envelope" and "Worked example".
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
| 409 | `too-many-devices` | The vault has ten active devices, the most it takes. Nothing was stored |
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
| Signing key pair | By each device for itself, together with its `age` key pair and its token | Signing envelopes, device records, revocations and key epochs. The private half never leaves the device |

Keys derived with HKDF:

| Derived key | From | `info` |
|---|---|---|
| Item ID key | `baseKey` | `strongbox-sync/2 item-id` |
| Base key | `baseKey` | `strongbox-sync/2 base` |

**`keyHash`** names a vault key without showing it. It is the hex SHA-256 of the UTF-8 text

`strongbox-sync/2|vault-key|<vaultId>|<epoch>|<vault key in base64>`

A vault key is 32 random bytes, so the hash gives no way to find it that is better than guessing 256 bits; it only shows which envelopes and epochs belong to one key. A device knows each of its vault keys by epoch and `keyHash`, because two keys can have one epoch number after a restore of the server.

**Wrapped keys.** `wrappedKeys` is the base64 of an `age` file, encrypted to one device's public key. Inside is the JSON

```json
{ "format": 2, "vaultId": "<vaultId>", "baseKey": "<base64>", "revoked": [ "<deviceId>" ], "receivers": [ "<deviceId>" ], "keys": [ { "epoch": 1, "key": "<base64>" } ] }
```

`keys` holds the vault keys that the wrapping device has, at most 450, so its receiver can also open old envelopes. It goes by rising epoch. "What an epoch carries" under "Key epochs" says which ones when there are more. `revoked` names the devices that the maker of the key epoch knew as revoked when it made the epoch, as "Key epochs" says, and `receivers` those that the epoch was wrapped for. In the file of an approval both are those of the epoch named by `keyEpoch`. `revoked` never names the maker of the epoch, nor the approving device. Where the wrapping device holds two keys with one epoch number, both stand in the file, and the one it seals with comes last. `age` does not say who wrapped a file. So the wrapped keys of a key epoch travel with the signature of its maker, and those of an approval with an HMAC made with the invite secret. A device checks that before it opens them.

The file of an approval also holds the approving device's list of devices, with the new device on it, see "The list of devices":

```json
"devices": [ { "deviceId": "<deviceId>", "publicKey": "age1...", "signingKey": "<base64>", "approvedBy": "<deviceId>", "revoked": false } ]
```

`publicKey` is null for a revoked device, because nothing is encrypted to it any more. The list leaves out each revoked device whose approver is revoked too. No record of such a device can pass again, see "Device records".

## Item ID

The internal name of an item is its name, or `<name>::<project>` for an item of a project, in lower case. Lower case is that of the invariant culture, letter by letter. Names that differ only in the case of letters are one name.

`itemId` = hex of HMAC-SHA256(item ID key, internal name in UTF-8).

One name is one item on every device and in every key epoch, whatever its spelling, and the server learns no name. `name` and `project` in a payload keep the spelling as saved.

## Payloads

An item, and a content that is only kept:

```
{ "format": 2, "kind": "item" | "kept", "itemId", "recordId", "name", "project" | null,
  "value", "deleted": false,
  "notes": { "purpose", "usedBy", "owner", "rotationDays", "status", "oldName" },
  "lastRotated", "changedAt", "changedBy": "<deviceId>", "settles": [ "<base>" ] }
```

- A removal is a **tombstone**: `deleted` is true, and `value` and `notes` are missing.
- `recordId` names the change record that made the revision. It is null in a rewrite after a revocation. In a payload of kind `kept` it is null, because a kept content is no accepted change.
- `settles` is empty but for a revision that decides a conflict. In a payload of kind `kept` it is always empty.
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
6. `name` and `project` stand in lower case, as in the internal name, and the number of bytes is that of the lower-case text. So a change of the spelling alone is no change and opens no conflict.
7. All other texts are taken as they are: no trimming, no change of case. In no text are line ends or the Unicode form changed. There is no byte order mark, and the last line ends with a line feed too.

`base` = hex of HMAC-SHA256(base key, the whole normal form). `valueBase` = hex of HMAC-SHA256(base key, only the `value` line, or the `deleted` line of a removal).

## Envelope

All the server and the proxy see of an item:

```json
{
  "itemId": "699a5395fa7245554ed33352ee3584864ad3a29574fec2543be445121d515273",
  "revision": 1,
  "keyEpoch": 1,
  "keyHash": "8de20f6a7cbb2c6b87efcb821f7207c986f1d0b8b57c8833b041abce594bae7d",
  "nonce": "QEFCQ0RFRkdISUpL",
  "tag": "FSRyNKGRN7tX71lCYDXmCA==",
  "ciphertext": "uXbb7iIbpH9wCGIEpyE4HHesp6GcNMKzTNK2aRSPokuuMSU8AOWYR3ikBLH7sYTd6q3cBYmPtM5N1/xSQ8BnJA3UkL4hQlgxiy5oEQe2AAJrdhbahtGdp3UEF6IRPFFG5SAioR7Xve2G/ZMlZQxravZhi2fz7GPI5+Oj2hj+CJLNc/EMm+QUdGTPAX7MmgMzODUsqeJ2Pznp9N3WTZXmizXgZFNv75XoU/13y3hmVOi6aQ6dn1ghodmABZ+Oy4Bix51cB6x9sh4N0uM1lwFgn/mLUVbzylEEnQdjEjEK79w43AIu8fMraPK7kTyGG9NFdMErtvjqFRLHNxZG6NE4au1fBm3pv8Wph71wD0orKhG7FTIzzpRYW1M8nQ8akL+6jgsHl8qP4PdMPZsxud5x97EPi1Hr3TrcqJ4lEPjShC5eUHtHeVTnRbmrE2VjBSbEmWWNPACHvtM0rz3dvAg7uCgE0snFfsJiaOj+xZ5ls9MnCI+Q0zJs6sv1PbRRf6G1UecrY16J0GxMsDxpN3kCA33X/6xMbPupHwKHyxLzYFV4dc8wvc8B5uoQJFFlFxp7u2BBT2v87ODafffCLEH2D0Ftqt6nARQ3crvLfuGaUlSYH2yG1A==",
  "signature": "YSVQU3dmV0XEfEnLTMv3Iixe+T/2g0wCdp9WAAexEauy1+gP+IJBBItdHb6Y5rYhAfQdvkmiB0nxPjYfa9BBhA==",
  "deviceId": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1",
  "updatedAt": "2030-01-05T09:30:01Z"
}
```

- The plaintext is the payload as JSON in UTF-8. The cipher is AES-256-GCM with the vault key of `keyEpoch`, a fresh random 12-byte `nonce` for every envelope, and a 16-byte `tag`. A reader refuses other lengths.
- The associated data is the UTF-8 text `strongbox-sync/2|<vaultId>|<itemId>|<revision>|<keyEpoch>`. So an envelope opens only as the item, the revision, the vault and the epoch it was made for.
- A client sends `itemId`, `revision`, `keyEpoch`, `keyHash`, `nonce`, `tag`, `ciphertext` and `signature`. The server adds `deviceId`, from the token, and `updatedAt`, from its clock. A `deviceId` sent along must be the sender's own, else the answer is 403. A sent `updatedAt` is ignored.
- `signature` is made by the device that makes the envelope, whatever its kind. It goes over
  `strongbox-sync/2|envelope|<kind>|<vaultId>|<itemId>|<revision>|<keyEpoch>|<keyHash>|<deviceId>|<hex SHA-256 of nonce, tag and ciphertext>`, where `kind` is the one in the payload and the hash goes over the bytes of the three, one after the other. So `deviceId` is proven by the signature. `updatedAt` is the server's word.
- `keyHash` is that of the vault key the envelope is sealed with. Before it opens an envelope, a reader looks for the key it holds with this `keyEpoch` and `keyHash`, and tries no other. So an envelope opens to one content only, whatever keys its maker had.
- **`envelopeHash`** is the hex SHA-256 of the UTF-8 text that `signature` goes over. It is not sent: each reader computes it. For an envelope that does not open, `kind` in that text is the kind the reader asked for. Two envelopes are the same when their `envelopeHash` is the same, and "the same envelope" means this everywhere in this file. Nothing else identifies an envelope. The `tag` does not, because who holds the vault key can make a second envelope with the same item, revision, epoch and `tag` and with other content. The revision and the hash of the ciphertext alone do not either.
- Which device made a change is told by `changedBy` in the payload. It is the word of the maker, is shown to people and plays no part in any decision. It differs from `deviceId` only in a rewrite, see "Rewriting after a revocation".
- An envelope of kind `item` has a revision from 1 up. A **kept envelope** and a **conflict envelope** have revision 0.

After decrypting, a reader checks that `itemId` inside equals the one outside, that `kind` is one it asked for, that `itemId` follows from name and project in lower case, in each choice of a conflict too, and that `signature` is right with the signing key of `deviceId`. For an envelope with revision 0 out of the history it asks for `kept` and `conflict`, and `kind` tells which it is. An envelope **does not open** when a check fails, when the device lacks the key, or when the device has no signing key for `deviceId`. That key comes from its list, or from a record under a revoked approver, see "Device records"; the maker then counts as revoked. For an unknown `deviceId` the device first brings its list up to date and tries again. What happens then depends on where it stands:

- **The current envelope of an item.** The device skips the item, names its ID and changes nothing of it. "An envelope that does not open" under "Conflicts" gives the way out.
- **An envelope in the history, or a conflict envelope of another device.** The device passes over this one envelope and names it. It adds nothing to the known contents, and the item is synced as usual.

**What a signature is worth.** What an envelope that opens may do depends on its maker:

| | Maker not revoked | Maker revoked, the same envelope as one this device took or sent | Maker revoked, any other envelope |
|---|---|---|---|
| Is taken as the current one, or compared with a record | Yes | Yes | No. The item is skipped and shown, see "An envelope that does not open" |
| Accepts a change record by its `recordId` and its content | Yes | Yes | No |
| Settles a conflict by its `settles` | Yes | Yes | No |
| Its content, or each choice of a conflict envelope, is known | Yes | Yes | Yes, because it stays readable in the history |
| Can be listed and brought back out of the history | Yes | Yes, marked with its maker | Yes, marked with its maker |

Kept envelopes and conflict envelopes are no revisions. They accept and settle nothing, whoever made them.

**Which key.** A device looks at the entries that `GET /v2/keys` holds now and that count on it ("Key epochs"), and takes the one with the highest epoch. Of two with the same number it takes the one with the greater `keyHash`, compared as text. It seals with the key of that epoch when all of this holds:

1. `revoked` in it names every revoked device that has to be named, see "Key epochs".
2. Neither its maker nor any of its `receivers` is revoked, and `receivers` holds every active device that passes. For a device that got this very epoch with its approval, it need not hold the device itself.
3. It carries the key that this device last sealed with, if any.

Otherwise, or where no entry counts, the device makes a new epoch first and seals nothing until that is stored. It does so in each run, also when it has nothing to seal, so a revoked device is shut out and a new one gets every key as soon as one device runs. It makes at most one new epoch in a run, and in that run it seals with it once the server has answered 200, whatever `GET /v2/keys` shows then.

The entry from its approval has no `keyHash`; the device takes that of the key in the file, the last one of that number. An envelope is opened with the key that its `keyHash` names, whichever epoch seals.

### Worked example

Made-up inputs: `baseKey` is the bytes 00 to 1f, the vault key of epoch 1 the bytes 20 to 3f, that of epoch 2 in the later examples the bytes 60 to 7f, the nonce the bytes 40 to 4b. `vaultId` is `a0a1a2a3a4a5a6a7a8a9aaabacadaeaf`.

| | |
|---|---|
| Name and project as saved | `demo.Api_Key` and `shop` |
| Internal name | `demo.api_key::shop` |
| `itemId` | `699a5395fa7245554ed33352ee3584864ad3a29574fec2543be445121d515273` |
| Notes | `usedBy` is `["web", "worker"]`, `rotationDays` is 90, `status` is `keep`, the others are missing |

Normal form, each line ending with a line feed:

```
name:12:demo.api_key
project:4:shop
value:10:made-up-01
usedBy:3:web
usedBy:6:worker
rotationDays:2:90
```

| | |
|---|---|
| `base` | `0b729abe9218f2631928419d395d3cbaa7e8c4d823278154f10e8f75ef9201cc` |
| `valueBase` | `dc51db5399d739b3616890ecbd3e9456f30386da3737bdb23f13c0a18b292d15` |
| `base` of the removal | `80cdc7b1770c201ffed23242abf38357851cf256a3cb60b59a6842a24e36668f` |

The payload, encrypted without the line feed at its end:

```json
{"format":2,"kind":"item","itemId":"699a5395fa7245554ed33352ee3584864ad3a29574fec2543be445121d515273","recordId":"e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1","name":"demo.Api_Key","project":"shop","value":"made-up-01","deleted":false,"notes":{"purpose":null,"usedBy":["web","worker"],"owner":null,"rotationDays":90,"status":"keep","oldName":null},"lastRotated":"2030-01-05T09:29:00Z","changedAt":"2030-01-05T09:29:00Z","changedBy":"d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1","settles":[]}
```

With `revision` 1 and `keyEpoch` 1 it gives the envelope shown under "Envelope". Its `envelopeHash` is `c1e31d13be1fe5516925c3957449106e29817b507f9ae3088b6794013eced780`. Its signature is checked with the `signingKey` shown under `POST /v2/first`. The `keyHash` is that of the vault key above.

A complete kept envelope, made by the same device. It holds the same content with the value `made-up-00`. Its `envelopeHash` is `c4d0a2a768f73f5dbc6a1c011b14f4d28a6ca15acb523d4f609bd60802b9861b`:

```json
{
  "itemId": "699a5395fa7245554ed33352ee3584864ad3a29574fec2543be445121d515273",
  "revision": 0,
  "keyEpoch": 1,
  "keyHash": "8de20f6a7cbb2c6b87efcb821f7207c986f1d0b8b57c8833b041abce594bae7d",
  "nonce": "UFFSU1RVVldYWVpb",
  "tag": "wNDrXYaDWG7deCg0hyioOQ==",
  "ciphertext": "yoLOfUNCFnkWNTg2T2LqwbjOdR0Tkwl0gND6M8RvTXCF5Hz6UBiAExChVXOJopjoz2UPe0dfrgFomDwSK6pGYJJJOsL0Y1iIvZQdrdDMVqyMKMHWMG9VnbAuCSA4W+JBPcpZSECtktjsy7eXNhd8xOxZyUKuIgmmAtuXmARzTTlGSRJmIGXdBFSD1uo5MfbXKrJIK977vRg69sxiMEMtbi0HpX2xwJuBXP0PnfzuQM+s+fotOtOGwPiDSGFj7Er253inpJprEGwP/K4kbf482bMoIB6NXjn8oxF+wXyl/+Cb8H6bLtXzvnLIEr7lMCNHMXypYu7/AxTdpLs5t6+eyCRn0JxDNPhL1hksm4VZ/XdFIPjGUQEKBqKBexAPqSarvKlCn0iLx3WhopU+wLahVcXhbrDUEgZLpRQKNb/qPtAowNM8ICRNppV/8TkjuuvJhbc04s5TWbZg0SVCiIB+rWgvhfLTPmqJciiHwrbCPypN4dqLvCdzph7c72zE06Haxp4a6GucF7JPIpnITS0zXnW7PRVet/Bdb9rgbxzz7Z2ZJEb+iWiHb9QJEbb8fV2t7Stgrwuw+w==",
  "signature": "o/cYPfSOE6wfffNGwAO/L4N+wf1ohEHL4DHpvnELGoXjHnb8gpXOX+WpvcgyczGNl1LKrVVd7wL2TN3GMQ6O7Q==",
  "deviceId": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1",
  "updatedAt": "2030-01-05T09:30:01Z"
}
```

A complete conflict envelope, made by the second device. Its signature is checked with the `signingKey` shown under `POST /v2/join`. Choice 0 is the item above, and choice 1 is a kept content with the value `made-up-00`. Its `envelopeHash` is `a8428b788dd62808f8bb44a0310c057b568ec0ad15e054c7a3f8faf50691db51`:

```json
{
  "itemId": "699a5395fa7245554ed33352ee3584864ad3a29574fec2543be445121d515273",
  "revision": 0,
  "keyEpoch": 1,
  "keyHash": "8de20f6a7cbb2c6b87efcb821f7207c986f1d0b8b57c8833b041abce594bae7d",
  "nonce": "cHFyc3R1dnd4eXp7",
  "tag": "X9Bp15YtWupyPVE652539g==",
  "ciphertext": "ElwEBKXFpioKIRJsSplpfQxp+o1qdw6ZrYgCPPZDu3SW/4K4l/ZmTpAiJFA2t/nDj8wgC5VWvkBF6pw+CW4K6OH9T8NfPjitcdX4M1/cuR6wx4i0BEeCUENDjj/XQtWvIESsUWnG/uByCO1ra8o07bUNNi1GKmUWhPeQSdmhc0tE45mlP8kNOrKtFXXzwibQ5y/HnkJFamxj6jVFbIU0VzV3gcVq5K440NGJRxwJFyX8Doojm6H4Tmpc/UeAQghJylstVXKa9+ikrMW20PjiosrFyOCW0w6C4yszOuFUPUEkIAzv8CaWCs5PWdN5gisYfugtYcDI2RpjDf6hm9nn1/ko1sypqf6K5I+IG3RP3ySi9Ctaj40ZTD82XaK8M7dZTOmgkXdHHR7fS4DxKpiKZn5/cC3ESAiWLLXDfRJ5Rctp3sY0r5zciBeUKbvBdZeyv32ksD1bQK4gann3qj0UF5epDYYlPUL9brVrhTij5qGxkEcgL/Mgtmryh9wAI0Hfjgdt5kemXPWksheLdj0ghXe6DPSdOTb0En3hu8Mhre+w2k/b7S3O709q4JLNoBxgtOYfo0XknkTCnncuLkpS/UY73KnYKmo114r55uGLe7mJSYSUdn/2m3MdDIJOM6FEcEW7m3ZaMTvZ2qUkCSxcdlLk6BHjf3gJINTvCYtPUEyo9fp2nN6yZU3eNMJFR4l7AdiitKX+QzeA4jrtPWXeOMKPwTX4gSr/ry/LAn09LHlTV5v5l9qvPpwcKWs3w6+Kd0Y7agtGBD/jfJLmrH0sLuD7K/NB1CVBgAkGycOAXgk0TrbV0HodV2sHyZ8xXPHoqX/ZFKf5weizBEV25xUVLCgnR9cZUgAaXc4FqPLx/r2Tf6kwJK+LjkndkoYDHTDF/INks9gaQPmNxZBrhnlgTBSW2Tj+EUQAabrLNN/jsKY60TYtIe71weFdmwK9R6jTj90lgn01S3DS0eBUvdisur67FIhazB4zq1VX4Q/4k5VmsaRgoODS+hWe4Fv2DVylm5cJlrTv7UrGNUWV970hy7zhHIYUeNuEntUmAsrUTT20tmIxxDWasEgqXGiAM4eWTjd2E93kE5Dy2Gv4Xn2Qik+jamdaESf7aa4Ou19SpaYC8tUP2UC3HY4AbJpmK/f+UGIt3aVNxdtYLtAQPDapvHP/8hY9NsXpA/PzLLteody7wIW0a3jFcsw4h5g0MHLSPAr7DXJeQl/wu/3YdDaqBhwltGkCN311TUiU5Gessm7ZVDta+r9xJ9QyyaP/fkfIxrxnuTw5DYye/+DQ2Krwx2NrhFUd/2AEy30CLf4FkQKw1z3DjE/eiDB5PK9Sn2fSOukIgLdtJOPnzWS4PnoMmOzRt0OFK4zaDLWWLTX664qSRXV63jsA6kPtzm9WqCy1ldhCA8Scr9mVF4lFWrSfbvl3G4+hAY8zbdowbcW7r7u9N966SSnEFjBDpypgCVWot3Lehf+rn2nIiDOd2Tq0cI+O9jerhur5YvI/vXqrsa83PviYaYqUmN94sf1Bw60RhkE0LB02vR8=",
  "signature": "zsFWlnRF2EzpshfIH3vUUcHfwKS6Her2+L8rUjcRK9Eshh2SHh9Ox+tsWHd+zKZ35p5AMpvxJkuAGgOIMnJEug==",
  "deviceId": "d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2",
  "updatedAt": "2030-01-05T09:30:01Z"
}
```

## Item routes

### `GET /v2/items`

The current envelope of every item, tombstones included. The server cannot tell which ones are tombstones. No request body.

Answer 200, one stored envelope for each item, all in one answer:

```json
{ "items": [ { "itemId": "699a5395fa7245554ed33352ee3584864ad3a29574fec2543be445121d515273", "revision": 1, "keyEpoch": 1, "keyHash": "8de20f6a7cbb2c6b87efcb821f7207c986f1d0b8b57c8833b041abce594bae7d", "nonce": "QEFCQ0RFRkdISUpL", "tag": "FSRyNKGRN7tX71lCYDXmCA==", "ciphertext": "uXbb7iIbpH9wCGIE...", "signature": "YSVQU3dmV0XEfEnLTMv3Iixe+T/2g0wCdp9WAAexEauy1+gP+IJBBItdHb6Y5rYhAfQdvkmiB0nxPjYfa9BBhA==", "deviceId": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "updatedAt": "2030-01-05T09:30:01Z" } ] }
```

Statuses: 200, 401, 429, 500, 503.

### `PUT /v2/items/:itemId`

Stores a new revision. The body holds `envelope`, `expectedRevision`, which is the revision the server has or 0 for none, and, when needed, `alsoKeep`, a list of kept envelopes of the same item.

```json
{
  "expectedRevision": 0,
  "envelope": { "itemId": "699a5395fa7245554ed33352ee3584864ad3a29574fec2543be445121d515273", "revision": 1, "keyEpoch": 1, "keyHash": "8de20f6a7cbb2c6b87efcb821f7207c986f1d0b8b57c8833b041abce594bae7d", "nonce": "QEFCQ0RFRkdISUpL", "tag": "FSRyNKGRN7tX71lCYDXmCA==", "ciphertext": "uXbb7iIbpH9wCGIE...", "signature": "YSVQU3dmV0XEfEnLTMv3Iixe+T/2g0wCdp9WAAexEauy1+gP+IJBBItdHb6Y5rYhAfQdvkmiB0nxPjYfa9BBhA==" },
  "alsoKeep": [ { "itemId": "699a5395fa7245554ed33352ee3584864ad3a29574fec2543be445121d515273", "revision": 0, "keyEpoch": 1, "keyHash": "8de20f6a7cbb2c6b87efcb821f7207c986f1d0b8b57c8833b041abce594bae7d", "nonce": "UFFSU1RVVldYWVpb", "tag": "wNDrXYaDWG7deCg0hyioOQ==", "ciphertext": "yoLOfUNCFnkWNTg2...", "signature": "o/cYPfSOE6wfffNGwAO/L4N+wf1ohEHL4DHpvnELGoXjHnb8gpXOX+WpvcgyczGNl1LKrVVd7wL2TN3GMQ6O7Q==" } ]
}
```

The server accepts when the stored revision equals `expectedRevision` and the revision of `envelope` is one above it. In one transaction it makes `envelope` the current one and adds it and every envelope of `alsoKeep` to the history. An envelope in `alsoKeep` with another revision than 0, or an `envelope` whose revision is not one above `expectedRevision`, is a 400.

Answer 200: `{ "revision": 1, "updatedAt": "2030-01-05T09:30:01Z" }`

Answer 409, with the envelope the server has, or null where it has none:

```json
{ "error": "conflict", "stored": { "itemId": "699a5395fa7245554ed33352ee3584864ad3a29574fec2543be445121d515273", "revision": 1, "keyEpoch": 1, "keyHash": "8de20f6a7cbb2c6b87efcb821f7207c986f1d0b8b57c8833b041abce594bae7d", "nonce": "QEFCQ0RFRkdISUpL", "tag": "FSRyNKGRN7tX71lCYDXmCA==", "ciphertext": "uXbb7iIbpH9wCGIE...", "signature": "YSVQU3dmV0XEfEnLTMv3Iixe+T/2g0wCdp9WAAexEauy1+gP+IJBBItdHb6Y5rYhAfQdvkmiB0nxPjYfa9BBhA==", "deviceId": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "updatedAt": "2030-01-05T09:30:01Z" } }
```

Statuses: 200, 400, 401, 403, 409, 413, 429, 500, 503.

### `GET /v2/items/:itemId/history`

Every envelope ever stored for the item, the current one included: revisions, kept envelopes, and the conflict envelopes of revoked devices. Each has its `entry` number. Entry numbers only grow, over all items together, and the list is in their order. No request body. An item the server does not know gives an empty list.

Answer 200:

```json
{ "entries": [ { "entry": 41, "envelope": { "itemId": "699a5395fa7245554ed33352ee3584864ad3a29574fec2543be445121d515273", "revision": 1, "keyEpoch": 1, "keyHash": "8de20f6a7cbb2c6b87efcb821f7207c986f1d0b8b57c8833b041abce594bae7d", "nonce": "QEFCQ0RFRkdISUpL", "tag": "FSRyNKGRN7tX71lCYDXmCA==", "ciphertext": "uXbb7iIbpH9wCGIE...", "signature": "YSVQU3dmV0XEfEnLTMv3Iixe+T/2g0wCdp9WAAexEauy1+gP+IJBBItdHb6Y5rYhAfQdvkmiB0nxPjYfa9BBhA==", "deviceId": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "updatedAt": "2030-01-05T09:30:01Z" } } ] }
```

Statuses: 200, 400, 401, 429, 500, 503.

### `POST /v2/items/:itemId/kept`

Adds kept envelopes to the history and changes no current revision. The server need not know the item. An envelope with another revision than 0 is a 400. Sending a content twice stores two entries, which does no harm.

```json
{ "envelopes": [ { "itemId": "699a5395fa7245554ed33352ee3584864ad3a29574fec2543be445121d515273", "revision": 0, "keyEpoch": 1, "keyHash": "8de20f6a7cbb2c6b87efcb821f7207c986f1d0b8b57c8833b041abce594bae7d", "nonce": "UFFSU1RVVldYWVpb", "tag": "wNDrXYaDWG7deCg0hyioOQ==", "ciphertext": "yoLOfUNCFnkWNTg2...", "signature": "o/cYPfSOE6wfffNGwAO/L4N+wf1ohEHL4DHpvnELGoXjHnb8gpXOX+WpvcgyczGNl1LKrVVd7wL2TN3GMQ6O7Q==" } ] }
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
  "device": { "deviceId": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "name": "device-one", "publicKey": "age1madeupkeyofdeviceone", "signingKey": "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE+aRvoirsGCrVTU14I1YOm8TYabmqKPI/ziIW6ScgMsC73nEW7Tg0QOQHno5a6is09fyE1qrcG2tp3VLrklkdlg==", "approvedBy": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "signature": "9bLizoTT3az7HmGGyGEXkdXvDVF86R/AyzZ/os6YTTssvHjl73frRPeXmPoYu0w9RZVtM/Dxgongcq+byq3Uhw==" },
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
  "signingKey": "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE5T4g1WX39LlVzMFHBl2usGKr2Ukp6E0WKO7NBLuZFpEgVL4NhlvbsBGJHR8ZEMvkj6j8GYPexyLJjPAr9Tx6+A==",
  "tokenHash": "9d7032a81a4759803fd46d974e594bcd4f7a3b8a5c07270e58e9e12c14fd4cf0",
  "hmac": "a96866cc8262d48199191d827200d16cdcc4f6eed75494301367874ee9ec9be1"
}
```

Answer 200: `{ "state": "waiting" }`. Answer 404: the invite is unknown, expired or already used, without saying which. Answer 409 `too-many-devices`: the vault has ten active devices.

Statuses: 200, 400, 404, 409, 413, 429, 500, 503.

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
  "hmac": "2a79a5b14a68bd48b051ad27b36fa22bffd4473fe9b31e4e888b28deef8e3291"
}
```

`open` means that no device has used the invite yet. Answer 404: the invite is unknown or expired.

Statuses: 200, 404, 429, 500, 503.

### `GET /v2/joins`

The waiting joins of live invites that the calling device made. No request body.

Answer 200:

```json
{ "joins": [ { "inviteId": "08352beb8e2c2e15770b23fa66cb9c17", "name": "device-two", "publicKey": "age1madeupkeyofdevicetwo",
  "signingKey": "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE5T4g1WX39LlVzMFHBl2usGKr2Ukp6E0WKO7NBLuZFpEgVL4NhlvbsBGJHR8ZEMvkj6j8GYPexyLJjPAr9Tx6+A==",
  "tokenHash": "9d7032a81a4759803fd46d974e594bcd4f7a3b8a5c07270e58e9e12c14fd4cf0", "hmac": "a96866cc8262d48199191d827200d16cdcc4f6eed75494301367874ee9ec9be1", "askedAt": "2030-01-05T09:31:00Z" } ] }
```

Statuses: 200, 401, 429, 500, 503.

### `POST /v2/joins/:id/approve`

Lets the waiting device in. `:id` is the invite ID, and only the device that made the invite may approve. The approving device makes the new device's ID.

```json
{
  "device": { "deviceId": "d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2", "name": "device-two", "publicKey": "age1madeupkeyofdevicetwo", "signingKey": "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE5T4g1WX39LlVzMFHBl2usGKr2Ukp6E0WKO7NBLuZFpEgVL4NhlvbsBGJHR8ZEMvkj6j8GYPexyLJjPAr9Tx6+A==", "approvedBy": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "signature": "0x5f3PWC+6c1tM3SHKZ7ZtiIFBF5oSCMnG/xnTQ6p0mElUj70LlMPSOI2osUebkBp68/xcdw87xirc/seiOEjQ==" },
  "keyEpoch": 1,
  "wrappedKeys": "bWFkZS11cCBhZ2UgZmlsZSAy",
  "hmac": "2a79a5b14a68bd48b051ad27b36fa22bffd4473fe9b31e4e888b28deef8e3291"
}
```

`signature` is the one under "Device records". `hmac` belongs to the approval, see "Joining". In one transaction the server stores the device record with the token hash of the join, and the wrapped keys. Name and both public keys must equal those of the join, and `approvedBy` must be the caller, else 400. An ID that the server knows already, as a device or as revoked, is a 409.

Answer 200: `{ "deviceId": "d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2" }`

Answer 403: another device made the invite. Answer 404: no live invite with a join has this ID. Answer 409 `too-many-devices`: the vault has ten active devices by now. Answer 409 `conflict`: the join is approved already.

`keyEpoch` is the epoch that the approving device seals with. The server does not compare it with its newest epoch, and an approval does not change what the newest epoch is. When another device adds an epoch at the same moment, the new device may get no key for it. It then skips the items sealed with that epoch and names them. It gets the key with the next epoch, which the first device that runs after the approval makes, because the new device is no receiver of the one before.

Statuses: 200, 400, 401, 403, 404, 409, 413, 429, 500, 503.

### `GET /v2/devices`

Every device record, revoked ones included. No request body.

Answer 200:

```json
{ "devices": [ { "deviceId": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "name": "device-one", "publicKey": "age1madeupkeyofdeviceone", "signingKey": "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE+aRvoirsGCrVTU14I1YOm8TYabmqKPI/ziIW6ScgMsC73nEW7Tg0QOQHno5a6is09fyE1qrcG2tp3VLrklkdlg==", "approvedBy": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "signature": "9bLizoTT3az7HmGGyGEXkdXvDVF86R/AyzZ/os6YTTssvHjl73frRPeXmPoYu0w9RZVtM/Dxgongcq+byq3Uhw==", "addedAt": "2030-01-05T09:00:00Z", "revokedAt": null } ],
  "revocations": [ { "deviceId": "d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3", "revokedAt": "2030-01-06T08:05:00Z", "revokedBy": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "revokeSignature": "KsSjd8d1iqqPUjxLxiVZ/szPcoiwR94bVn1b+CyprqKLV6KWx4kgTVS7VIX6puxf8RakbiF5fJ7xIi0TKO8QTQ==" } ] }
```

`revokedAt` is null for an active device. `revocations` holds the signed revocations, in the order in which the server stored them, also those of IDs that it has no device record for. A device that was revoked on the database file has a `revokedAt` and no revocation there. Statuses: 200, 401, 429, 500, 503.

### `POST /v2/devices/:id/revoke`

Revokes a device as "Revoking" says. The server stores one revocation for each pair of `:id` and calling device, with the caller as `revokedBy` and `signature` as `revokeSignature`.

```json
{ "signature": "LMzBG6bGCoQgjZxXTis8Dik/SlTg+jmUggl8E5U6562And4h3sM9vhhRGrc9y0AegoIXsHe7SvgYaplXAT5jog==" }
```

Answer 200: `{ "revokedAt": "2030-01-06T08:00:00Z" }`. For a device that is revoked already, `revokedAt` stays that of the first time, and the revocation of another caller is stored beside the ones before. An ID without a device record can be revoked too. Of such revocations the server keeps the newest 50 of each calling device, and a further one takes the place of the oldest.

Statuses: 200, 400, 401, 413, 429, 500, 503.

### `GET /v2/keys`

The wrapped keys of the calling device, by rising epoch, and the newest epoch of the server. That is the highest one that `POST /v2/first` or `POST /v2/keys` stored, whether or not it counts on any device. It serves only for the number of the next epoch. No request body.

Answer 200:

```json
{ "newestEpoch": 2, "keys": [
  { "epoch": 1, "keyHash": null, "previousEpoch": null, "madeBy": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "wrappedKeys": "bWFkZS11cCBhZ2UgZmlsZSAy", "signature": null },
  { "epoch": 2, "keyHash": "36f4e5f47709e9b9815f80b5ed01d8a199ccdde8b50d7411393343ac2ecbb710", "previousEpoch": 1, "madeBy": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "wrappedKeys": "bWFkZS11cCBhZ2UgZmlsZSAz", "signature": "Jp68eEjv75T230p2bNMvEwedRGp78bGvJs/KSM5sLDYi+KryUpMZrKAWjW/RXm1iDrJ4RH0KZNS4m2XyD2G2fA==" }
] }
```

An entry with `previousEpoch` null is the one the device got when it was added, and it takes nothing from it here. The server does not know its `keyHash`, which is null. Its `epoch` is the `keyEpoch` of the approval, 1 for a first device, its `madeBy` is the device that wrapped it, and its `signature` is null. An entry of `POST /v2/keys` with the same number stands beside it. In such an entry `madeBy` is the device that sent it, by its token. Statuses: 200, 401, 429, 500, 503.

### `POST /v2/keys`

Adds a key epoch, with wrapped keys for every active device, the caller included.

```json
{ "epoch": 2, "keyHash": "36f4e5f47709e9b9815f80b5ed01d8a199ccdde8b50d7411393343ac2ecbb710", "previousEpoch": 1, "keys": [
  { "deviceId": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "wrappedKeys": "bWFkZS11cCBhZ2UgZmlsZSA0", "signature": "/mKLs5zrUnCxrowzJ+D+JbCoZzrnvwsO+L8gvAERNZe3vKrJh3vVaVXlopnpdHxI/iZmA25LyhdqhSkqbWefzw==" },
  { "deviceId": "d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2", "wrappedKeys": "bWFkZS11cCBhZ2UgZmlsZSAz", "signature": "Jp68eEjv75T230p2bNMvEwedRGp78bGvJs/KSM5sLDYi+KryUpMZrKAWjW/RXm1iDrJ4RH0KZNS4m2XyD2G2fA==" }
] }
```

`previousEpoch` serves only the compare of the server. `keyHash` is that of the new vault key. `signature` is the one under "Key epochs".

Answer 200: `{ "newestEpoch": 2 }`. An `epoch` that is not one above `previousEpoch` is a 400.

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
{ "envelope": { "itemId": "699a5395fa7245554ed33352ee3584864ad3a29574fec2543be445121d515273", "revision": 0, "keyEpoch": 1, "keyHash": "8de20f6a7cbb2c6b87efcb821f7207c986f1d0b8b57c8833b041abce594bae7d", "nonce": "cHFyc3R1dnd4eXp7", "tag": "X9Bp15YtWupyPVE652539g==", "ciphertext": "ElwEBKXFpioKIRJs...", "signature": "zsFWlnRF2EzpshfIH3vUUcHfwKS6Her2+L8rUjcRK9Eshh2SHh9Ox+tsWHd+zKZ35p5AMpvxJkuAGgOIMnJEug==" } }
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
{ "conflicts": [ { "itemId": "699a5395fa7245554ed33352ee3584864ad3a29574fec2543be445121d515273", "deviceId": "d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2",
  "envelope": { "itemId": "699a5395fa7245554ed33352ee3584864ad3a29574fec2543be445121d515273", "revision": 0, "keyEpoch": 1, "keyHash": "8de20f6a7cbb2c6b87efcb821f7207c986f1d0b8b57c8833b041abce594bae7d", "nonce": "cHFyc3R1dnd4eXp7", "tag": "X9Bp15YtWupyPVE652539g==", "ciphertext": "ElwEBKXFpioKIRJs...", "signature": "zsFWlnRF2EzpshfIH3vUUcHfwKS6Her2+L8rUjcRK9Eshh2SHh9Ox+tsWHd+zKZ35p5AMpvxJkuAGgOIMnJEug==", "deviceId": "d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2", "updatedAt": "2030-01-05T09:30:01Z" } } ] }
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
3. The inviting device finds the join in `GET /v2/joins` and checks this HMAC. When it does not fit, it sends no key. When it fits, the device reads the keys and the devices as in each run, see "Key epochs". An epoch that does not count stops no approval. Where the device may not seal with the epoch it has, it makes a new one first. A device whose list is full approves nobody. Then it makes a device ID, signs the device record, wraps its keys and its list of devices to the public key, and approves with an HMAC, keyed with the invite secret, over
   `strongbox-sync/2|approve|<vaultId>|<inviteId>|<deviceId>|<approvedBy>|<publicKey>|<signingKey>|<tokenHash>|<keyEpoch>|<hex SHA-256 of the age file>`.
4. The new device gets `approved` from `GET /v2/join/:id`. It checks this HMAC with its own public keys and token hash before it opens the file. The vault ID inside must equal the one outside, `keys` must hold a key for `keyEpoch`, and `devices` must hold the approving device and, under the ID given, the new device with its own two public keys. Neither of the two may be revoked there or stand in `revoked`. Only then does it keep anything. That epoch counts on it, and `devices` becomes its list of devices.

A join that is not finished when the invite expires leaves nothing on the new device, and a new invite starts over. If it was approved already, its record is in the list of devices and is revoked there.

## The list of devices

Every device keeps its own list of devices: ID, both public keys, approver, and whether the device is revoked. **The list, and not the server, says whom to trust.** The first device starts it with itself. Every other device gets it with its approval, inside the file that the HMAC with the invite secret covers.

- A device is its ID on the list. Its name is no proof of anything: two devices can have the same one, so a list for a person shows the ID beside it.
- An ID on the list never gets another key. What a device sends to another one is encrypted to the `publicKey` on the list.
- A device that is on the list and that the server does not name stays as it is. Absence is no revocation.
- At most 20 devices on the list are trusted, which means not revoked. A person revokes those that nobody uses any more.

**Who is revoked.** One kind of revocation is stored on the list and never taken back. The other two count only as long as the server shows them:

| What the server shows | Counts |
|---|---|
| A right signature of a trusted device, for an ID on the list | For ever, whatever the server says later |
| A `revokedAt` without such a signature, for an ID on the list | While it is shown |
| A right signature of a trusted device, for an ID that is not on the list | While it is shown. When a record of that ID passes, the ID goes on the list as revoked |

So a false `revokedAt` ends with the lie, and a revocation that a revoked device made up for an unknown ID is worth nothing. A name in the `revoked` of a key epoch revokes nobody.

**Sent again.** A restored server can lack a revocation. Where the server shows no signed one by a trusted device for an ID that is revoked on the list, the device sends its own with `POST /v2/devices/:id/revoke` and reads the devices again. For an ID whose approver is revoked too it does so only when the server shows that device as active.

**A device that finds its own ID revoked** seals nothing, makes no epoch, sends no revocation and says so. When the revocation is one that counts for ever, or the server answers 401, it leaves and joins again.

## Device records

Each record is signed by the device that approved it. The first device signs its own. `signature` goes over

`strongbox-sync/2|device|<vaultId>|<deviceId>|<name>|<publicKey>|<signingKey>|<approvedBy>`

The server keeps the record as it was sent. A device looks at the records after it has found out who is revoked, an approver before the devices it approved:

- **A record of an ID on the list** passes when both keys and the approver equal those on the list and the signature is right.
- **A new record** passes when its approver is on the list and not revoked, the signature is right with the signing key that the list holds for that approver, and the list holds fewer than 20 trusted devices. The device then goes on the list. A new record that names itself as approver never passes. When the list is full, the device says so.
- **A record under a revoked approver** has a right signature of an approver who is revoked, or whose own record is one of these. It does not pass and does not go on the list. It only proves a signing key: what that device wrote opens as written by a revoked device.

An active device whose record does not pass is named. It gets no keys and is to be revoked.

## Revoking

Any joined device can revoke another one.

1. The revoking device signs
   `strongbox-sync/2|revoke|<vaultId>|<deviceId>|<revokedBy>`, where `deviceId` is the device to be revoked and `revokedBy` the revoking one, and sends `POST /v2/devices/:id/revoke`. Within one transaction the server stops the token, stores the revocation, drops the revocations of IDs without a device record that this device stored, deletes the device's health report and moves its open conflict envelopes into the history of their items. So a device that is gone leaves no report and no open conflict, and its choices stay readable to the others. The same can be done on the server's database file while the server is stopped, without a signature. That counts only as long as the server shows it, so the device is revoked from another device as well.
2. The revoking device marks the ID on its list. It shows which devices the revoked one approved and offers to revoke them too, before the next step. The same goes for each of those. Every other device that marks an ID also names the devices on its own list that this ID approved, because the server can have hidden one from the revoking device.
3. It makes a new key epoch, as "Which key" under "Envelope" asks: no epoch from before names the revoked device.
4. It rewrites the items of the revoked device, see below.

The revoking device remembers the ID until all of this is done, and its next run finishes what a stop left. Until then the revocation is not complete. When that device cannot finish it, or the device was revoked on the database file, revoking it again from any other device does steps 2 to 4 there.

**A device that left and joined again** has a new ID, and nobody uses the old one any more. After its first sync under the new ID it offers to revoke the old one, also when the server does not know it because its database was restored. It does so after that sync and not before, because it can rewrite only what it has read.

### Rewriting after a revocation

The revoking device vouches for what it knew. For each item whose current envelope the revoked device made, and which it had taken or sent before as the same envelope, it stores the same content once more, removals included: an ordinary `PUT` with the next revision, the new key epoch and its own signature. The payload stays the same, but for `recordId`, which is null, and `settles`, which is empty. The rewritten revision becomes the last seen.

- The open records and conflicts of the item go first: the table under "What a device sends" is asked before, also for a rewound item. When a record is sent, the current envelope is the revoking device's own, and there is nothing to rewrite.
- A 409 means that the item moved on. The device looks again, and rewrites only when the revoked device made the current envelope.
- An item of the revoked device that the revoking one had not read is not rewritten. It is shown on every device that had not read it, and a person picks.

So a device that joins later finds no current item of a revoked maker, but for those that wait for a person.

The revoked device keeps what it has already read, so the secrets it could read are to be changed where they are used.

## Key epochs

A key epoch is signed by its maker, once for each receiver, over

`strongbox-sync/2|epoch|<vaultId>|<epoch>|<keyHash>|<madeBy>|<deviceId>|<hex SHA-256 of the age file>`

where `deviceId` is the receiver.

**Reading.** In each run, before it seals anything, a device reads `GET /v2/keys` and then `GET /v2/devices`, in this order, so that the maker of an epoch is known when the epoch is looked at. It brings its list of devices up to date and then goes through the entries by rising epoch. An epoch **counts** on a device when the device made it, got it with its approval, or finds all of this in an entry that it did not take before:

- `madeBy` is on its list and not revoked now, and the signature is right with the signing key that the list holds for `madeBy`.
- The file opens, `vaultId` and `baseKey` inside equal its own, and `keys` holds a key for this epoch whose `keyHash` is the one of the entry.
- `revoked` inside does not name `madeBy`.

An entry was taken before when the SHA-256 of the text its signature goes over is that of an entry this device took. An epoch that counted once goes on counting, also when its maker is revoked later. "Which key" then does not choose it.

Anything else is ignored and named. It does not keep the device from using the entries after it, and it is looked at again in the next run.

**Keys for opening.** A device keeps every vault key in the file of an entry with a right signature, also when the maker is revoked and the epoch does not count. Such a key only opens envelopes, and what an envelope may do depends on its maker. A device never drops a vault key.

**Making.** A device makes a new epoch only when "Which key" asks for one:

1. It reads keys and devices as above.
2. The number is one above the newest epoch of the server, and `previousEpoch` is that newest one. Nothing else goes into the number: not the epochs this device made or saw before, and not the numbers in envelopes. When the newest epoch is the highest number there is, the device says so and makes none.
3. It wraps the file for every active device. When one of them does not pass, it names that device and makes no epoch, because the server refuses an epoch that leaves out an active device. A person revokes that device first.
4. `revoked` names each ID that is revoked for this device now and whose approver is not revoked, is the ID itself or is not known. A device whose approver is revoked too need not be named: it can only have a key as a receiver, and point 2 of "Which key" looks at those. So a stolen device adds no name but its own, however many it approved or made up.
5. After a 409 it reads again, and uses an epoch that another device made meanwhile, when "Which key" allows it.

So a key epoch that counts nowhere, which any valid token can store, uses up a number and stops neither a later epoch nor a join. An epoch that the server lost or hides is no candidate, and nothing has to be numbered above it.

**What an epoch carries.** A file holds at most 450 keys: that of the new epoch and those that the device holds. The same goes for the file of an approval. When the device holds more, it reads the history of every item and the open conflicts, leaves out envelopes whose signature is wrong, and takes keys in this order until the file is full:

1. The key of the new epoch, and the one that this device last sealed with.
2. The keys that envelopes of trusted makers name, the newest entry first.
3. The keys that only envelopes of revoked makers name. One key of each maker goes in turn, in the order of the entries. A maker whose approver is revoked too shares the turn of that approver.
4. The keys that no envelope names.

So what a stolen device puts there comes after every key that a trusted device needs, once the stolen one is revoked. Where there is room, a key goes along also when nothing names it now, because the server may only hide what does.

**Sizes.** An epoch always fits into a request of 1,048,576 bytes. The largest one has ten receivers, 1,000 names in `revoked` and 450 keys:

| Part | Bytes, at most |
|---|---|
| A name or a receiver, `"<32 hex digits>",` | 35 |
| A key, `{"epoch":<19 digits>,"key":"<44 characters>"},` | 83 |
| Everything else in the file, and what `age` adds, also for a post-quantum key | 2,300 |
| The file: 2,300 + 35 x 1,010 + 83 x 450 | 75,000 |
| The file in base64 | 100,000 |
| Its entry in `keys`, with ID, signature and field names | 180 more |
| The request: 10 x 100,180 + 150 | 1,001,950 |

The order above keeps to 450 keys. A stolen device cannot make an honest one reach 1,000 names either: once it and the devices it approved are revoked, those named are itself, the devices approved by one that is trusted now, and the unknown IDs that trusted devices revoked, at most 50 for each of ten. A device that would have to name more than 1,000 says so and makes no epoch.

An approval has one receiver. Beside the 75,000 bytes above, its file holds the list: at most 20 trusted devices at 2,300 bytes, because a post-quantum `publicKey` has about 1,960 characters, and at most 1,000 revoked ones at 330 bytes, which stand there without their `publicKey`. That is 451,000 bytes, and about 602,000 in base64.

New envelopes use the new epoch. What is stored stays as it is: a new epoch makes no new revisions.

## Revisions and history

- **Order.** The revision of a new envelope is one above the stored one, 1 where the server has none. The stored revision counts even when its envelope does not open. A revision that this device saw before and that the server does not hold now does not count, so a false or lost number stops nothing. When the stored revision is the highest number there is, the device names the item and sends nothing.
- **Compare and store.** The server compares `expectedRevision` and stores in one transaction. Of several writers with the same `expectedRevision`, one wins. Within one database no revision number of an item is used twice, also after a removal, because a removal is a revision like any other.
- **History.** No envelope in the history is ever changed or deleted by a request. A reader opens each as its own kind. The choices of a conflict envelope count as known values, and settle nothing.
- **Lost answers.** A device that finds the `recordId` of its own change in a revision (kind `item`) of the item's history, with the `base` of that change's content, counts the change as accepted, when the table under "Envelope" lets that revision accept a record. It never sends it again, whatever is current by now. The same `recordId` with another content accepts nothing, because any holder of the vault key can copy it. A device that got no answer from `POST /v2/join` asks `GET /v2/join/:id`: `open` means send again. After `POST /v2/first` it asks `GET /v2/keys` with its new token: 200 means that it was added. A 409 for a repeated approval or a repeated `POST /v2/keys` can mean that the first one was stored. After an approval the device looks in `GET /v2/devices` for the ID that it made for the new device, with the signature it made. After `POST /v2/keys` it looks in `GET /v2/keys` for its own `signature`. For an invite whose answer was lost, it makes a new code. All other requests can be sent again as they are.
- **Keeping the loser.** `alsoKeep` puts values that would otherwise be lost into the history, in the same transaction as the revision that takes their place.
- **Keeping what was found.** A content whose value is known and whose notes alone are unknown goes into the history by itself, with `POST /v2/items/:itemId/kept`, before the device writes over it. It opens no conflict.

## What a device sends

**Only recorded changes become revisions**, but for the rewriting after a revocation, which repeats a content that is current already. Each change on a device is a change record with an ID, made before the vault is written. The vault itself is never a source of revisions: a value that changed or vanished without a record is not sent as one. The oldest open record of an item goes first. All items of the vault are synced but `tools.StrongboxSelfTest`, in any spelling.

**Every run compares every item.** A device fetches all envelopes, and the history of each item that is not as last seen, has an open record or conflict, or is held on the device otherwise than the server has it.

For each item a device remembers the revision and `envelopeHash` it last saw, and the `base` and `valueBase` of every revision it took or sent, with their revision and `envelopeHash`. An item whose current envelope does not open, or is not taken because its maker is revoked, is skipped before this point, and its records wait. The states of the server, first match wins:

- **Rewound:** the server's revision is below the one this device last saw, or the server's history does not hold the same envelope. That covers a lower revision, the same number with other content, an item that is gone, and a restored server that has since moved past the number.
- **Nothing:** no envelope, and this device never saw one.
- **As last seen**, **newer value**, **newer tombstone**. For an open record, a newer revision whose `base` equals that of the revision last seen counts as last seen, and `expectedRevision` is the newer one. So a rewrite causes no conflict. Without a record it is a newer value or tombstone and is taken as usual, which makes it the last seen.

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

**Known contents.** A content is known when it stands among the revisions this device took or sent whose envelopes the server's history holds now, in the server's history, in an open record or in the item's open conflict. Its value is known when its `valueBase` stands there. In the history that needs an envelope that opens, whether or not its maker is revoked since. A revision whose envelope the history lacks stays on the device's own list, because the server may only hide it, and makes nothing known until it is there again.

**What goes along.** Before a record is dropped or a content is written over, each value in it is known apart from that record, or is kept in a conflict. Therefore:

- A record remembers what the device held before the change. If that is not known otherwise, it goes along in `alsoKeep`.
- An unknown value that was written past Strongbox is not sent as a revision. It becomes an open conflict.
- A known value with unknown notes goes into the history by itself, as a kept envelope.

## Conflicts

A device stores each of its open conflicts with `PUT /v2/conflicts/:itemId` and clears it with `DELETE` once it is closed. After each run the server's list equals the device's own.

A conflict of a revoked device can still come from the server, for example after a restore. The maker is the `deviceId` inside the envelope. Each of its choices is shown as written by a device that was cut off, and none of them is the default.

Any device can settle the conflict of any other. The pick is an ordinary change: a new revision with the chosen content, a removal included. Its `settles` holds the `base` of every choice the person saw, the chosen one included, and `alsoKeep` holds the other choices. A removal holds no value and need not be kept.

A device closes a kept value when it equals the server's content, or when a pick settled it. For that, two things must hold: its `base` stands in `settles` of a revision above the one up to which the device has looked for picks, and the history of the item holds the same content. The history holds it as an item, a kept envelope or a choice of a conflict envelope that opens, whether or not its maker is revoked since. A kept removal holds no value and needs no place in the history. A kept value that the history lacks stays open. Only `settles` in payloads of kind `item` counts, and only when the table under "Envelope" lets that revision settle. That mark starts at the server's revision when the conflict opens, 0 where the server has nothing. After each comparison it becomes the server's revision. For a rewound item it starts at the highest revision this device took or sent whose envelope the server's history still holds, 0 for none, also when the conflict was open before. When no kept value is left, the conflict is closed. So one pick, whose `alsoKeep` puts the other values into the history, closes a conflict on every device that held the same values, also when the item changed again after it.

### An envelope that does not open

Any valid token can store an envelope that no device can open, and it stays the current one after the token is revoked. A person decides what takes its place:

- The device's list of conflicts shows the item as unreadable on the server when the device holds the key that `keyEpoch` and `keyHash` name, or when `GET /v2/keys` has no entry with both that counts. When there is such an entry, the device takes the key first and tries again.
- The list says that the server's value could not be read and may be newer than this device's, and gives the date of this device's value, its `lastRotated`. The device may merely lack the key. Devices that could open the newer value take a pick like any other newer value, without a question.
- The same goes for a current envelope that opens but whose maker is revoked, when this device had not taken or sent the same envelope before. The list then says that a device that was cut off wrote it, and gives the date of this device's value. The envelope stays readable in the history, marked with its maker.
- The first choice is this device's own side: the content of its newest open record, a removal included, else the value it holds, else a removal if it last saw a tombstone.
- For a current envelope whose maker is revoked, the content of that envelope is a further choice. It is marked as written by a device that was cut off, and it is never the first one and never the default. Where this device has no side of its own, the choices are a removal and that content.
- For an envelope that does not open, a device without a side of its own offers no choice. The item is listed by its item ID, and a person can set it aside. It then leaves the list of this device and is no fault. Nothing is sent, the envelope stays on the server, and the item comes back to the list when another envelope takes its place, when it opens, or when this device has a side of its own, such as a value saved since. The device remembers the `envelopeHash` for this.
- A pick writes the chosen content as an ordinary revision, with `expectedRevision` set to the revision that is shown this way. When the person takes the content of the revoked device, this device's own value goes along in `alsoKeep`. The table under "What a device sends" is not asked for it. After a 409 nothing is stored and the person is asked again. That envelope stays in the history, so a device that has its key can still open it there.
- Without a pick nothing is sent.
- Each device finds this by itself. It is not stored as a conflict envelope.

## Joining and leaving a vault with content

A device that has joined makes a record based on nothing for each item in its vault that has no open record, and the table above does the rest: the same content is `equal`, and another content or a tombstone is a `conflict`. So an item that was removed while a device was away is never sent again by itself.

A device that leaves asks the server nothing. It keeps its vault, its open records, which are then based on nothing, and its conflicts. The server's content in such a conflict becomes one of the kept values. The mark up to which the device has looked for picks is cleared. Its token, its keys and its list of devices serve no longer. A cleared mark closes nothing by picks, and the first comparison after joining sets it to the server's revision. A new join gives a new device ID, new key pairs and a new list. The old ID stays trusted on the lists of the others until it is revoked, which "Revoking" offers. When the device joins another vault, its items have other IDs there.

## A restored database

- **Items.** Each device notices for each item by itself that the server was rewound. Nothing is sent or taken by that alone: equal contents stay as they are, and others become a conflict.
- **Devices.** A restored database holds the device records of its time. The token of a device that was revoked since then works again until the device is revoked again. That is done before the server can be reached from outside, and the first run of a device that has the revocation on its list does it too. The lists do not change: devices that heard of the revocation wrap no key for that device and seal with no epoch of it. A device added since then is unknown, gets 401, and leaves and joins again. Then it offers to revoke its old ID.
- **Revocations.** Devices send those that the database lacks again, see "The list of devices". A revocation that was made on the database file alone is gone. The database can also lack rewrites. Revoking the same device again rewrites its current items again.
- **Keys.** The database can lack the newest key epochs. Devices then use the highest one that it holds. A device that sealed with a lost one makes a new epoch first, which carries that key, so the others can open what was sealed with it. A device that lacks a key skips the items sealed with it and names them. It gets the key with the next epoch that a device holding it makes, or when it leaves and joins again through such a device.

## What the protocol guarantees, and by which rule

| Guarantee | Rule |
|---|---|
| A value cannot be passed off as another item, revision or vault | "Envelope", associated data |
| An envelope has one content on every device | "Envelope", `keyHash` |
| An older state of the server replaces nothing on a device that saw a newer one | "What a device sends", rewound |
| A pick, whoever made it, closes no value that the history lacks | "Conflicts" |
| A change that was not sent yet is not overwritten | "What a device sends", the table and known contents |
| Nothing is overwritten silently, as long as the server is honest | "Revisions and history", compare and store; "What a device sends" |
| A removal is remembered, and no revision number is used twice | "Revisions and history", compare and store |
| One device can be shut out without the others, whatever it stored before | "Transport and sign-in", device token; "Revoking"; "Envelope", which key; "Key epochs", the number, what an epoch carries and sizes |
| What a server said while it lied stops nothing once it is honest again | "The list of devices", who is revoked; "Key epochs", the number; "Revisions and history", order |
| An envelope, a device record, a signed revocation or a key epoch comes from the device it names | "Envelope", "The list of devices", "Device records", "Key epochs" |
| What a device writes after it was cut off is taken by no device that heard of it | "Envelope", `envelopeHash` and what a signature is worth |
| The server and the proxy cannot read names, projects or values | "Item ID", "Envelope" |
| Stored data offers no passphrase to guess, because every key is random | "Keys" |
| Every item is synced, without being marked | "What a device sends", every run compares every item |
| The admin token stands in no log and no file of the server | "Transport and sign-in", admin token |

## Limits

What a dishonest server can do:

- The server, or someone who controls it or the proxy, can withhold news, show a brand-new device an old state, and refuse service.
- It can show two devices different states. When one device changes an item on top of the older state and the server later shows both changes as one history, the higher revision is taken without a conflict. The server can then drop the other value from the history.
- It sees item IDs, sizes, times, revision numbers, which key an envelope is sealed with, which device wrote what, device names, public keys and health reports. The size of a value stays visible.
- The proxy sees device tokens and could use them until the devices are revoked. A token cannot open an envelope.
- While it hides new epochs, or answers 200 and loses them, each device makes one new epoch in each run. Devices cannot open each other's new envelopes until an epoch gets through. No device seals with a key that a revoked device it knows of holds.
- While it falsely shows a device as revoked, the others give it no new key and take nothing new from it. That ends with the lie.
- What it wrote into its own database stays there. A stored revision or epoch near the highest number there is leaves no number after it. The way out is a backup from before, and no device keeps anything that stands against one.

What a stolen token can do by itself until it is revoked:

- Store envelopes that do not open and key epochs that count nowhere. Devices name them. A person's pick replaces such an envelope, and a later key epoch passes over such an epoch.
- Revoke devices, because the server stops the token of a device that any device revokes. A device revoked that way leaves and joins again through one that is still active. When it has revoked every other device, its own token is stopped with `-RevokeDevice` on the server, which works on the database file while the server is stopped. The others then leave and join a new vault, on a new database.
- Add devices, whose own tokens go on working after the stolen one is revoked. They get no vault key and their records do not pass. Every device names them, and they have to be revoked before a new key epoch can be made. Until then they also take some of the ten places.
- Write false health reports for its device, clear that device's open conflict, or put back an older conflict envelope of it that still opens. All of that goes when the device is revoked.
- Fill the server with history entries, key epochs and device records without a bound. Nothing deletes them, also not the revocation. They cost space and time, because devices read them, and change nothing else. The way out is a backup from before, or a new vault on a new database.

What a stolen or revoked device can do:

- A stolen device, with its token and its keys, can do everything until it is revoked: read, change, approve devices, make key epochs, revoke the others, and fill lists and epochs so that others cannot seal. The devices it approved are shown when it is revoked, on every device that has them on its list. A server that is dishonest too can hide one of them from the revoking device. Another device that knows it goes on trusting it until a person revokes it there.
- Two devices that revoke each other both lose their tokens. When no other device is left, that takes a new vault on a new database, and a device that should stay out is stopped with `-RevokeDevice`.
- A revoked device keeps the keys and values it had. With `baseKey` it can test a guessed name against an item ID, also for later items. With the token of another device it can store envelopes that do not open, because their signature is wrong. Together with whoever controls the server it can store envelopes with its own signature. They are shown to a person and never taken by a device that heard of its revocation.
- What a stolen device changed before it was revoked, and what the revoking device had read of it, is vouched for like any other content. The same goes for what a device took from it before it heard of the revocation, when that device then revokes it again: the rewrite carries that value to the others. Earlier values are in the history.
- Until the epoch and the rewriting that complete a revocation are stored and read, devices that have not heard of it seal with a key that the revoked device holds. It cannot fetch those envelopes with its own token.

What an honest device can miss:

- A device that slept through a revocation, or from which the server withholds it, goes on trusting the revoked device until it hears of it.
- A revocation made on the database file alone counts only while the server shows it. One for an ID that a device has no record of counts there only while the server shows it from a device that is still trusted.
- A device that first hears of a new device after the approver was revoked does not trust the new one. That one is revoked, and leaves and joins again.
- A device that lacks a vault key skips the items sealed with it until a device that holds the key makes a new epoch, or until it leaves and joins again through such a device. An epoch of its own does not help it.
- When a device holds more than 450 vault keys, a device that joins later does not get all of them. It can miss old entries of the history: the oldest that trusted devices wrote, when they alone name more than 450 keys, and those that a device wrote which was revoked since, after a stolen one had filled the places. The devices that hold the keys can still open them, and bring them back.
- An item whose current envelope no device can open, and for which no device has a side of its own, stays on the server. A person sets it aside on each device.

Bounds:

- A vault has at most ten active devices. The server refuses a join beyond that with `too-many-devices`, and it is possible again when a device was revoked.
- A list holds at most 20 trusted devices. A new one is not trusted until a person revokes some that nobody uses.
- An epoch names at most 1,000 revoked devices. A vault that has revoked more devices which were approved by devices still trusted needs a new vault on a new database.
- `CF-Connecting-IP` is believed as it comes, because only the proxy and programs on the same machine can reach the server. Such a program can get around the count of failed sign-ins.
