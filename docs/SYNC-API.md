# Strongbox sync protocol 2

This is the contract between a Strongbox device and the sync server in `server/`. Both are built from this file. The server stores encrypted envelopes and one signed list of devices. It holds no key it could use, and it learns neither the name, the project nor the value of a secret.

An **item** is one secret with its notes. A **device** is one machine that joined the server. A **vault** is the set of items that the devices of one server share. A **revision** is one accepted state of an item, a removal included. The **owner** is the person who holds the sheet with the owner key. The **list** is a document signed with that key. It alone says which devices are **members**.

## Conventions

- Every route lies under `/v2`. Bodies are JSON in UTF-8, with `Content-Type: application/json`. A body or a list in which a name or a text holds half of a surrogate pair counts as no JSON. A reader ignores fields it does not know. A field that a route reads and that stands twice in one object gives 400. A field that a route calls optional may be null or missing, which mean the same.
- `<...>` stands for a value. In text that goes into an HMAC, a signature, a hash or associated data, numbers are decimal without leading zeros.
- The examples hold made-up values. A text that ends in `...` is shortened. One envelope of each kind and one list stand in full.
- Bytes are standard base64 with padding, unless this file says hex. Hex is lowercase.
- `vaultId`, `deviceId` and `recordId` are 16 random bytes in hex. `itemId` is 32 bytes in hex, `inviteId` 16 bytes in hex.
- Times are UTC text such as `2030-01-05T09:30:00Z`. The server's clock decides about invites and failed sign-ins.
- Revisions, versions of the list, key epochs and entry numbers are whole numbers from 1 up. They are signed 64-bit numbers, written as plain JSON numbers, and no reader may round them. Revision 0 marks an envelope that is no revision, and `expectedRevision` 0 means that the server has none.
- HKDF is HKDF-SHA256 with an empty salt, the given text in UTF-8 as `info`, and 32 bytes of output unless stated.
- HMACs are HMAC-SHA256 over UTF-8 text, written in hex, and compared in constant time. Fields in that text are joined with `|`. A device name stands in it as the base64 of its UTF-8 bytes.
- A device name has 1 to 100 bytes in UTF-8 and no control characters.
- Signatures are ECDSA over the curve P-256 with SHA-256, over UTF-8 text built like that of an HMAC. A signature is the 64 bytes `r` and `s` one after the other, in base64. A public signing key is the DER form SubjectPublicKeyInfo in base64: 91 bytes, with the curve by its name and the point uncompressed. A reader refuses any other.
- The server checks the signature of a list and no other. Devices check all.
- A `publicKey` is the text that `age` gives: `age1` and more lower-case letters and digits, 2,000 characters at most. A field with a `|` in it goes into no HMAC and no signature: the request that holds it is refused.

## Transport and sign-in

The server listens on `127.0.0.1` only. Other devices reach it through a proxy that speaks HTTPS. A client requires HTTPS, except for `127.0.0.1`, follows no redirect and sends its token only to the server it joined.

- **Device token.** The device makes 32 random bytes and writes them as base64. It sends that text as `Authorization: Bearer <token>`. The `tokenHash`, the hex SHA-256 of the text, stands in the list. The token of a device is valid while the list that the server holds has a member with its hash. The server compares in constant time and stores no token.
- **Admin token.** Whoever starts the server gives it on stdin. The server writes it nowhere. Only `POST /v2/first` accepts it, in the same header.
- **Routes without a token.** `GET /v2/health`, `POST /v2/join`, `GET /v2/join/:id` and `PUT /v2/list` need none and ignore one that is sent. All others but `POST /v2/first` need the token of a member. A missing token, a wrong one and that of a removed device give the same 401.
- **Stopped devices.** The token of a stopped member works for `GET /v2/list` only. Every other route that needs a token answers it with 403 `stopped`.
- **Failed sign-ins.** An answer 401 counts as a failure of the sender's address, which is the header `CF-Connecting-IP` when present and else the address of the connection. An IPv6 address counts by its first 64 bits, because one host usually has all that begin with them. After 10 failures within 10 minutes, the server gives 429 in place of 401 to that address until 10 minutes have passed since the first of them. The token, or the owner's signature on a list, is checked first, and what is valid passes whatever the count says. A 429 is not counted. The server keeps the counts of 1,000 addresses. For one more it drops the one whose first failure is the oldest.
- **Body size.** The server reads a body up to its limit and refuses a longer one: 65,536 bytes for `POST /v2/invites`, `POST /v2/join` and `PUT /v2/devices/:id/health`, and 1 MB (1,048,576 bytes) for all others.
- **Size of an envelope.** The size of a content is the number of bytes of its normal form, with name and project in the spelling as saved, and 80 for its two times, whatever they hold. Each `"` and `\` of its texts counts as 2 and each control character (U+0000 to U+001F) as 6. The size is at most 64,000. The `ciphertext` of an item or a kept content has at most 72,000 bytes, which holds such a content with its `settles`, and that of a conflict envelope at most 750,000. The server refuses more with 413.
- **Room of a device.** For each device ID the server stores at most 100,000,000 bytes of envelopes and at most 1,000 new items, which are envelopes stored with `expectedRevision` 0. It counts every envelope that came with the token of that ID and is still stored, as JSON text. Beyond either number it answers 507 and stores nothing of the request. A pick stores what only an open conflict envelope holds in the room of the device on which it is made. Lists, stops, invites and health reports need no room.
- **Pages.** `GET /v2/items`, `GET /v2/items/:itemId/history` and `GET /v2/conflicts` answer in pages. A page ends with the entry that brings it to 1,000,000 bytes or more. Its `next` is null on the last page, and else a text that gives the page after it when it is sent back as `?after=<next>`. The entries stand in a fixed order: by item ID, by entry number, and by item ID and then device ID. What the server does not hold is known only when the last page was read. A page with a `next` and no entry, or a `next` that comes twice, counts as no answer.
- **Answers.** A client reads at most 4 MB of an answer. A longer one counts as no answer.
- **Log.** The server keeps the newest 20 MB of its log.

### Statuses

An error answer is `{ "error": "<word>" }` and holds no other detail, but for the fields that a route names with its 409. The log holds no body and no token.

| Status | Word | Meaning |
|---|---|---|
| 200 | | Done. What the request asked for is stored |
| 400 | `bad-request` | The body is not JSON, a field is missing or malformed, a number is out of its bounds, or IDs in body and path differ |
| 401 | `unauthorized` | No valid token, or `PUT /v2/list` without the owner's signature |
| 403 | `forbidden` | A valid token, but for something that belongs to another device |
| 403 | `stopped` | The token of a member that another one had stopped |
| 404 | `not-found` | No such route, device or live invite, or the server has no list yet |
| 409 | `too-many-devices` | The list has more than ten members. Nothing was stored |
| 409 | `too-many-invites` | The device has ten live invites. Nothing was stored |
| 409 | `conflict` | The stored state is not the one the request was made for. Nothing was stored |
| 413 | `too-large` | The body or an envelope is above its limit |
| 429 | `too-many-failures` | As 401, after too many failures from this address |
| 500 | `server-error` | The request failed. Nothing of it was stored |
| 503 | `busy` | The database stayed busy for 5 seconds, or the server holds as many requests as it can, see "Limits". Nothing was stored |
| 507 | `no-room` | The device has used up its room. Nothing was stored |

Checks run in the order 409 of `POST /v2/first`, 401 or 429, 403 `stopped`, 413, 400, 403 `forbidden`, 404, 409, 507. Before all of them come 400 for what is no HTTP request, and 503 when the server holds as many requests as it can. The 503 for an answer without room, see "Limits", comes last. Two routes differ. `PUT /v2/list` needs no token and has its own order, which stands there. `POST /v2/first` answers a wrong signature with 400, because its sign-in is the admin token and the server knows no owner key yet.

A client tries 5xx, but not 507, again twice with growing pauses. No answer at all leaves open whether the request was stored, see "Lost answers".

## Keys

| Key | Made | Used for |
|---|---|---|
| Owner key pair | By the first device, once for each vault | Signing the list. The private half stands on the sheet and nowhere else |
| `baseKey` | 32 random bytes, once, by the first device | Item IDs and `base`. It never changes |
| Vault key | 32 random bytes, a new one with every list, by the device on which the list is made | Envelopes |
| `age` key pair | By each device for itself | Receiving `baseKey` and the vault keys. The private half never leaves the device |
| Signing key pair | By each device for itself, together with its `age` key pair and its token | Signing envelopes. The private half never leaves the device |

**The owner key on paper** is the private number of the key pair as 32 bytes, the highest first, in base32 (RFC 4648, `A` to `Z` and `2` to `7`) without padding. That is 52 characters, shown in 13 groups of four. A reader drops blanks and hyphens and takes lower case as upper case. A device takes it at a hidden prompt only, computes the public half and compares it with `ownerKey`. When they differ, the typing was wrong. The private half is never an argument, stored, sent or logged, and it is dropped when the list is made. The bytes `01` to `20` (hex) give `AEBA GBAF AYDQ QCIK BMGA 2DQP CAIR EEYU CULB OGAZ DINR YHI6 D4QA`.

Keys derived with HKDF:

| Derived key | From | `info` |
|---|---|---|
| Item ID key | `baseKey` | `strongbox-sync/2 item-id` |
| Base key | `baseKey` | `strongbox-sync/2 base` |

**Key epoch.** The epoch of a vault key is the version of the list that brought it. Two keys can have one epoch, because two lists can have one version, see "Which list counts".

**`keyHash`** names a vault key without showing it. It is the hex SHA-256 of the UTF-8 text

`strongbox-sync/2|vault-key|<vaultId>|<epoch>|<vault key in base64>`

A vault key is 32 random bytes, so the hash gives no way to find it that is better than guessing 256 bits.

## The list

```json
{ "format": 2, "vaultId": "a0a1a2a3a4a5a6a7a8a9aaabacadaeaf", "version": 2,
  "ownerKey": "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEUVw9brnjlrkE0/7Kf1T9zQzB6Ze/N13KUVrQpsO0A19FNr46UPMY+/mlR1kCoiFQK+8NV+CMU7LMClbxfZ+TVA==",
  "members": [
    {"deviceId": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "name": "device-one", "publicKey": "age1madeupkeyofdeviceone", "signingKey": "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE+aRvoirsGCrVTU14I1YOm8TYabmqKPI/ziIW6ScgMsC73nEW7Tg0QOQHno5a6is09fyE1qrcG2tp3VLrklkdlg==", "tokenHash": "c57cc3b55d39f9a6f772f508e3821e0a280822352c0d0f0d259fba63b74da9a0", "keys": "bWFkZS11cCBhZ2UgZmlsZSAy"},
    {"deviceId": "d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2", "name": "device-two", "publicKey": "age1madeupkeyofdevicetwo", "signingKey": "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEHxQBRr+xslH4T03b4NTNz9d6/ZhKlSDjV5QCH4MSu57smVoIsfp3BN89zAtQqWZSY/t3Eflfn4pEnFCW5HyJKw==", "tokenHash": "9d7032a81a4759803fd46d974e594bcd4f7a3b8a5c07270e58e9e12c14fd4cf0", "keys": "bWFkZS11cCBhZ2UgZmlsZSAz"} ],
  "former": [ {"deviceId": "d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3", "name": "device-three", "signingKey": "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEJh7701UM8GjvAT7XNmujL11v5Ve0sqvOit5Yy6FopV4XiKCymlamq+xAhMDJa9PcvKa1B/NdvqnphXCEedi9yQ=="} ],
  "vouched": ["0e767b9de7a11886f563b6644327ba66ad1c855a0f17d452c91268f34c346e59"] }
```

Any JSON text with these fields is a list. The one in the examples has these fields in this order, without the line feeds and blanks between them.

- `version` is 1 for the first list and one more for each list made from another.
- `ownerKey` is the public half of the owner key.
- `members` has 1 to 10 entries, in any order. In a `name`, here and in `former`, only `"` and `\` are escaped, so it takes at most 200 bytes. `keys` is the base64 of an `age` file, encrypted to the `publicKey` of that member alone.
- `former` names each device that was a member and is none any more. Its signing key is still needed to open what it wrote.
- `vouched` holds the `envelopeHash` of envelopes that former members made and that still count, see "What a signature is worth". It has at most 2,000 entries, and none twice. Their order says which keep their place first, see "Making a list".
- No `deviceId` stands twice in `members` and `former` together, and no `tokenHash`, `publicKey` or `signingKey` twice in `members`.

Inside the `age` file is the JSON

```json
{ "format": 2, "vaultId": "a0a1a2a3a4a5a6a7a8a9aaabacadaeaf", "baseKey": "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=", "newest": "36f4e5f47709e9b9815f80b5ed01d8a199ccdde8b50d7411393343ac2ecbb710", "keys": [ { "epoch": 1, "key": "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8=" }, { "epoch": 2, "key": "YGFiY2RlZmdoaWprbG1ub3BxcnN0dXZ3eHl6e3x9fn8=" } ] }
```

`keys` holds every vault key, in any order. `newest` is the `keyHash` of the one that this list brought, whose epoch is the version of the list. Other keys can have the same epoch.

A list travels as `list`, the base64 of its exact bytes. **`listHash`** is the hex SHA-256 of these bytes, and `signature` is made with the owner key over

`strongbox-sync/2|list|<listHash>`

Server and devices keep the bytes and the signature as they came.

### Which list counts

Of two lists the one with the higher version is greater, and at one version the one whose `listHash` is greater, compared as text. The greatest list that a device has seen counts on it, and it never goes back to a lesser one. The same holds for the server.

A list is right for the server when its signature fits the `ownerKey` that the server has from the first list, its `ownerKey` and `vaultId` are those of the first list, and it has the form above. A device compares with its own list in the same way. It also asks that the list has it as a member with its own two public keys and its token hash, and that the `age` file opens and holds the same `vaultId` and `baseKey`, and the key that `newest` names, with this version as its epoch.

What a device does with the list that the server shows:

- Without the owner's signature, it is named and passed over. The run goes on with the device's own list.
- With the signature, greater, and not right in another way, it ends the run. That list may have removed a device, so nothing is sealed with an older key. The way out is a new list, made on a device for which it is right, or a new vault when there is none.
- With the signature, greater and right, it is taken. Its entry with this device's keys and token hash gives the `deviceId`, also when the device had another one before, which then is former here. That happens when one join was signed twice. When the list, or what the device keeps beside it, cannot be written, the run ends.

### What a device keeps

The list that counts, with its signature. Three things that only grow with every list it takes:

- every ID it saw on a list, with name and signing key
- which of them are **former here**: each that stands in `former` of a list it took, and each that was on one list it took and is no member of a later one. A list that has such an ID as a member again does not change this
- every vault key

These three are stored as one and written in one step, apart from the list and after it. A list that is put back from a backup can be older than they are, and they still name whom a later one removed. When they lack an ID, a former member or a vault key of the list, the device takes that list again from its own copy, `age` file included. That also makes a run whole that broke off between the two writes. When they are those of another vault, nothing of them is used. The device looks for this before it asks for the server's list, in each run and when a list is made.

And the hashes that it keeps as vouched for: those of a list it takes, in their order, and behind them those it kept before. It keeps the first 2,000.

### The start of each run

A device begins each run with `GET /v2/list`.

1. **200.** The device takes the server's list when it is greater. When it is lesser, the device brings its own with `PUT /v2/list`. A 409 means that the server has a greater one by now. The device reads again, once, and takes the list of that answer when it is greater. It does not bring its own a second time.
2. **401 or 429.** The device brings its own list, whatever the answer reads again, once, and goes on when that gives 200, with the list of that answer when it is greater: a restored server had forgotten the device. When the bringing gives 404, the server has no list at all. The device says that, changes nothing and ends the run. After 401 or 429 again it is no member any more: it says so, changes nothing and ends the run. A person has it leave. Any other answer, or none, ends the run and says nothing about the device.
3. When `stops` names this device, it says who asked for the stop, and ends the run.
4. When a device that is former here is a member of the list that counts, or is not named in it at all, this device says that the removal has to be made whole on it, and ends the run. It first asks the server to stop such a member, whatever that answers. Only an earlier ID of its own may be missing from the list. A device whose own present ID is former here asks for no stop and makes no list: it says that it has to leave and join again, and ends the run.
5. When the list that counts lacks an ID or a vault key that this device keeps, the device says that the owner has to make a new list on it, and goes on.

Points 4 and 5 happen when two lists were made from one, for example after a restore. Making a new list on the device that says so, as below, joins what the two hold. When two devices say so, it is done on each.

**One run uses one list.** Points 1 to 5 settle it, and nothing later in the run reads or takes another. When an envelope that the device reads names a key or a `deviceId` that it does not keep, the run ends there, and a new run begins with `GET /v2/list` and reads everything anew. What the first one stored or sent stays. The second run does not end for this reason. There the envelope does not open. A device does one thing at a time: a run, making a list, sending a pick, joining or leaving. A run that the others would have to wait for breaks off at its next request.

Later in the run, an answer 401, 429 or 403 `stopped` ends it. What was stored stays stored, nothing else changes, and the next run begins with the list. After any other error, or no answer, to a request about one item the device names the item, leaves its records and conflicts as they are and goes on with the next item. Without a whole answer to `GET /v2/items` the run ends.

**A device seals with one key only:** the one that `newest` names in the list that counts.

### Making a list

Every change of the members is a new list, made on a member. One list may add one device and remove others at once. A list without a change of members is allowed too.

1. The person types the owner key.
2. The device reads the list as in points 1 and 2 of a run. A stopped device can do all of this too. A device that is no member cannot.
3. It makes the new list from the list that counts on it:
   - `version` is one more. `vaultId` and `ownerKey` stay.
   - `members` are those of the list that counts, without the ones to be removed and without anyone who is former here, and with the one to be added. The device itself cannot be removed on itself.
   - `former` is every other ID that the device keeps.
   - `vouched` is filled in this order, up to its 2,000 places:
     1. the hashes that the device keeps as vouched for, in their order. One is dropped when the device knows that its item moved on: it took that envelope or read it in the history of the item, and the one it last saw is another.
     2. the `envelopeHash` that the device last saw of each item whose maker this list removes, the earliest `updatedAt` first
     3. the same for each item whose maker is no member of the list that counts either, such as one that an earlier list left out
   - The new vault key is 32 random bytes. Each member gets a new `age` file with `baseKey`, every vault key that the device keeps, and the new one, which `newest` names.
4. It signs the list and sends it with `PUT /v2/list`, with `madeFrom` set to the `listHash` of the list that counted.
5. After 200 it takes the list. After a 409 `conflict` it starts again at 2, three times at most. When the list that counts holds the whole change by then, it is done and no other list is made. A device whose keys stand in the list is not added again. Without an answer it sends the same request again: a list that the server holds already gives 200. When no answer comes at all, it says that this is open; the next run finds the list if it was stored.
6. It drops the owner key.

When hashes find no place, the device says how many and which devices made them. "Without its hash" under "What a signature is worth" says what follows. What a stolen device made in bulk came last, so it is left out before the values from the time before. `updatedAt` decides nothing else.

A list with more than ten members is not sent, and neither is one whose request, computed with all 2,000 places of `vouched` taken, is above 1 MB. The device says so.

Sizes are computed for `age` 1.4.0, whose keys are post-quantum by default: a public key has 1,959 characters, and `age` adds 1,659 bytes to a file.

**A removal always fits.** Each part of a list has a bound, and only the owner key adds to it. Computed with all places of `vouched` taken, a list that removes a device is smaller than the one before it: the file and the entry of the removed member take more than 3,100 bytes and 115 for each vault key, while the new key adds at most 121 for each of the others and `former` 531.

With ten members a vault has room for some 470 lists when each name has 200 bytes, and for some 550 with short names. With four members it is 840 and 1,110. "Bounds" says what comes then.

### The first device

It makes the vault ID, `baseKey`, the first vault key, its token and its key pairs, and the owner key pair. It shows the owner key once for the sheet and has it typed back. Only when that fits does it store or send anything. Then it signs a list of version 1 with itself as the only member and empty `former` and `vouched`, and sends it with `POST /v2/first`. A new vault always gets a new owner key.

### Adding a device

An invite code is 32 bytes in hex, on one line: 16 random bytes, then the first 16 bytes of the SHA-256 of the owner's public key in its DER form. It lives for 10 minutes by the server's clock and works once. HKDF splits the 16 random bytes, not their hex text:

| Part | `info` | Output | Who sees it |
|---|---|---|---|
| `inviteId` | `strongbox-sync/2 invite-id` | 16 bytes, in hex | The server |
| Invite secret | `strongbox-sync/2 invite-secret` | 32 bytes | Only the two devices |

The examples in this file use the invite code `c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0f1d59449b727165de732bf283338122b`. It gives the `inviteId` `08352beb8e2c2e15770b23fa66cb9c17` and the invite secret `71abfa33b9a98c3aecbfb6fb650cf5812b1f040a8b6050e728d30cfee9ec045b` (in hex).

1. A member makes the code and sends `inviteId` with `POST /v2/invites`. A person or a pipe carries the code to the new device.
2. The new device makes its token and its two key pairs. It sends `POST /v2/join` with an HMAC, keyed with the invite secret, over
   `strongbox-sync/2|join|<inviteId>|<name>|<publicKey>|<signingKey>|<tokenHash>`.
3. The inviting device finds the join in `GET /v2/joins` and checks this HMAC. When it does not fit, the device says so and makes no list. When it fits, it shows the name, and the person types the owner key. The device gives the new one a random `deviceId`, the same for each try with this join, and makes a list with it. When the new device was a member before under another ID, the same list can remove that one.
4. The new device asks `GET /v2/join/:id` until the state is `done`, then `GET /v2/list` with its token. When the invite ends meanwhile, it tries `GET /v2/list` once. It checks that the hash of `ownerKey` begins with the second half of the code, that the signature fits, and that exactly one member has its two public keys and its token hash. That entry gives its `deviceId`. The other checks of "Which list counts" follow. Only then does it keep anything.

A join that was not finished leaves nothing on the new device, and a new invite starts over. If a list has the device already, the next list removes that entry.

### Removing a device

The person has a new list made without it, on any other member. When the server has stored that list, the removal is complete: the token is dead, the new vault key is not wrapped for the removed device, and `vouched` says what still counts of what it wrote. There is no state between. Each other member goes over to the new list and key with its next run.

The device on which this is done takes nothing more from the removed one first: what it has not read is not vouched for and goes to a person. For a device that was not stolen, a normal run before the removal saves these questions.

The removed device keeps what it has read, so the secrets it could read are to be changed where they are used.

### Stopping a device

Without the sheet, any member can ask the server to stop another one with `POST /v2/devices/:id/stop`. The server then refuses its token until a list counts there that lacks the stopped device or the one that asked for the stop. No other list ends a stop. A request that the server was already answering when the stop came can still be stored. A stop is no removal: the device stays a member, and its keys stay good. Every device shows the stops that `GET /v2/list` names, with the words that the removal is still to be done.

A device that was stopped by mistake or was found again is removed and invited anew, which one list can do.

## Item ID

The internal name of an item is its name, or `<name>::<project>` for an item of a project, in lower case. Lower case is that of the invariant culture, letter by letter. Name and project come from the internal name: it is split at its last `::` when at least one character stands before that and one after it. Else the whole is the name, and there is no project. The spelling as saved is split at the same place. So `a::b` saved without a project is the name `a` in the project `b`. A payload always holds the two as this split gives them.

`itemId` = hex of HMAC-SHA256(item ID key, internal name in UTF-8).

One name is one item on every device and under every vault key, whatever its spelling, and the server learns no name. Lower-case names are compared character by character. The store of a device can take two of them for one, for example when they differ in an invisible character. Then the step of the item that comes second is refused, see "Nothing of one item holds up anything else". `name` and `project` in a payload keep the spelling as saved.

## Payloads

An item, and a content that is only kept:

```
{ "format": 2, "kind": "item" | "kept", "itemId", "recordId", "name", "project" | null,
  "value", "deleted": false,
  "notes": { "purpose", "usedBy", "owner", "rotationDays", "status", "oldName" },
  "lastRotated", "changedAt", "changedBy": "<deviceId>", "settles": [ "<base>" ] }
```

- A removal is a **tombstone**: `deleted` is true, and `value` and `notes` are missing.
- `recordId` names the change record that made the revision. In a payload of kind `kept` it is null, because a kept content is no accepted change.
- `settles` is empty but for a revision that decides a conflict. In a payload of kind `kept` it is always empty.
- `usedBy` is a list of texts, none of them empty, `rotationDays` a whole number from 0 to 2,147,483,647, the other notes are texts. Any of them may be null or missing. A sender leaves out the empty entries that its device holds.
- `lastRotated` and `changedAt` are texts of at most 40 characters, whose form a reader does not check. They are shown to people and play no part in any decision. Either may be null, and a sender gives null for a longer one.

In the JSON of a payload only `"`, `\` and the characters U+0000 to U+001F are escaped, and no blanks stand between its parts.

A payload **has the form** when it is such an object with every field that is not called null or missing here, each of its type, with either a `value` or `deleted` true, when its content is not too large, and when `name` and `project` are what the split under "Item ID" gives. Its content must also come out of the store of a device as it went in. So no text in it holds half of a surrogate pair. `name` as spelled, not in lower case, does not begin with `psht:`, and neither `name` nor `owner`, each as spelled, begins with `/Date(` or with a date and a capital `T` like `2030-01-05T`, with any digits: the store gives back a time in place of such a text. A conflict has the form when each of its choices has it.

An open conflict:

```
{ "format": 2, "kind": "conflict", "itemId", "name", "project" | null, "foundAt",
  "choices": [ { "origin": "record" | "outside" | "server", "payload": <payload> } ] }
```

Choice 0 is what the server has, 1 the newest value kept on that device, 2 and up the older ones. There are at most 100, and no more than the envelope holds. The payload of choice 0 has kind `item`, those of the others have kind `kept`. Where the server has nothing, choice 0 is a tombstone without `recordId`. `origin` tells people where a choice comes from and plays no part in any decision:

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
6. `name` and `project` stand in lower case, as in the internal name, and the number of bytes is that of the lower-case text.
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

- The plaintext is the payload as JSON in UTF-8. The cipher is AES-256-GCM with the vault key that `keyEpoch` and `keyHash` name, a fresh random 12-byte `nonce` for every envelope, and a 16-byte `tag`. A reader refuses other lengths. The server refuses an envelope with a field of a wrong length, and stores no field that it does not know.
- The associated data is the UTF-8 text `strongbox-sync/2|<vaultId>|<itemId>|<revision>|<keyEpoch>`. So an envelope opens only as the item, the revision, the vault and the epoch it was made for.
- A client sends `itemId`, `revision`, `keyEpoch`, `keyHash`, `nonce`, `tag`, `ciphertext` and `signature`. The server adds `deviceId`, from the token, and `updatedAt`, from its clock. A `deviceId` sent along must be the sender's own, else the answer is 403. A sent `updatedAt` is ignored.
- `signature` is made by the device that makes the envelope, whatever its kind. It goes over
  `strongbox-sync/2|envelope|<kind>|<vaultId>|<itemId>|<revision>|<keyEpoch>|<keyHash>|<deviceId>|<hex SHA-256 of nonce, tag and ciphertext>`, where `kind` is the one in the payload and the hash goes over the bytes of the three, one after the other. `updatedAt` is the server's word.
- `keyHash` is that of the vault key the envelope is sealed with. Before it opens an envelope, a reader looks for the key it holds with this `keyEpoch` and `keyHash`, and tries no other.
- **`envelopeHash`** is the hex SHA-256 of the UTF-8 text that `signature` goes over. It is not sent: each reader computes it. For an envelope that does not open, `kind` in that text is the kind the reader asked for. Two envelopes are the same when their `envelopeHash` is the same, and "the same envelope" means this everywhere in this file. Nothing else identifies an envelope: who holds the vault key can make a second one with the same item, revision, epoch and `tag`.
- Which device made a change is told by `changedBy` in the payload. It is the word of the maker, is shown to people and plays no part in any decision.
- An envelope of kind `item` has a revision from 1 up. A **kept envelope** and a **conflict envelope** have revision 0.

After decrypting, a reader checks that the payload has the form under "Payloads", that `itemId` inside equals the one outside, that `kind` is one it asked for, that `itemId` follows from name and project in lower case, in each choice of a conflict too, and that `signature` is right with the signing key of `deviceId`. For an envelope with revision 0 out of the history it asks for `kept` and `conflict`, and `kind` tells which it is. An envelope **does not open** when a check fails, when the device lacks the key, or when the device keeps no signing key for `deviceId`. For an unknown key or `deviceId` the run ends first, once, see "One run uses one list". What happens then depends on where it stands:

- **The current envelope of an item.** The device skips the item, names its ID and changes nothing of it. "An envelope that does not open" under "Conflicts" gives the way out.
- **An envelope in the history, or a conflict envelope of another device.** The device passes over this one envelope and names it. It adds nothing to the known contents, and the item is synced as usual.

### What a signature is worth

An envelope **counts** when its maker, the `deviceId` that its signature proves, is a member of the list that counts on this device and is not former here. An envelope of a former member counts too when this device took or sent the same envelope before, or keeps its `envelopeHash` as vouched for. What an envelope that opens may do:

| | It counts | It does not count |
|---|---|---|
| Is taken as the current one, or compared with a record | Yes | No. The item is skipped and shown, see "An envelope that does not open" |
| Accepts a change record by its `recordId` and its content | Yes | No |
| Settles a conflict by its `settles` | Yes | No |
| Its content, or each choice of a conflict envelope, is known | Yes | Yes, because it stays readable in the history |
| Can be listed and brought back out of the history | Yes | Yes, marked with its maker |

Kept envelopes and conflict envelopes are no revisions. They accept and settle nothing, whoever made them.

**Without its hash.** A hash that found no place in `vouched`, or was dropped, takes the first three rights from an envelope of a former member, on a device that never took it, however long that device was away. That costs questions and no value. An item with such a current envelope waits for a person, who sees this device's side and that content. A record that such an envelope had accepted stays open, and the table under "What a device sends" compares it with the current one, which gives `equal` or `conflict`. A kept value that such a pick had settled stays open.

An envelope can be sealed with an older key, by a device that had not read the newest list yet.

### Worked example

Made-up inputs: `baseKey` is the bytes 00 to 1f, the vault key of epoch 1 the bytes 20 to 3f, that of epoch 2 the bytes 60 to 7f, the nonce the bytes 40 to 4b. `vaultId` is `a0a1a2a3a4a5a6a7a8a9aaabacadaeaf`.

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

With `revision` 1 and `keyEpoch` 1 it gives the envelope shown under "Envelope". Its `envelopeHash` is `c1e31d13be1fe5516925c3957449106e29817b507f9ae3088b6794013eced780`. Its signature is checked with the `signingKey` of the first member under "The list". The `keyHash` is that of the vault key above.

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

A complete conflict envelope, made by the second device with the vault key of epoch 2. Its signature is checked with the `signingKey` shown under `POST /v2/join`. Choice 0 is the item above, and choice 1 is a kept content with the value `made-up-00`. Its `envelopeHash` is `7a2f5d8a664eab9ae8694526c7ea5a971fa232f2fa156461e2d88ee9590dd595`:

```json
{
  "itemId": "699a5395fa7245554ed33352ee3584864ad3a29574fec2543be445121d515273",
  "revision": 0,
  "keyEpoch": 2,
  "keyHash": "36f4e5f47709e9b9815f80b5ed01d8a199ccdde8b50d7411393343ac2ecbb710",
  "nonce": "cHFyc3R1dnd4eXp7",
  "tag": "2Fyf1DhMQaPkFCtOdU4pdQ==",
  "ciphertext": "Yth3kBEBEK9wzRUmsFCZFHCI3mtdWcFF/o+/lutD388draKRy/fvpgrFu/peGkjsXn0xssrfmWK4b98SW5n1ubhq5Ltv5xKadrMoVhnPBSKMLQnhqLo3EckJ/1/rZVpLk1TBPUQY1Sp8caD0uqDFbn2oONaOLq8P2kiUmKyWreZd6aA/dB8ePzTz8Plas3nD2/72BQFtn/ARTvn5QWGDJ8N3bMZQ6iFjhIE2GxdgC8VZ4A7lPamLE+fkGejBs8eLO1zQCeZ0r2gmFvrZYdi041DWapP4aa3ysMBP3mw0RGSMysnQ3AV42R+YSdnhdo0BHGrhpJn1S6ryUervrQerpUNOFlV4sbnmDMSUJQFgZLZFmJliHP/A8mEJkHiXpSlAIQf7rjP9xRUxe9qdn/741XNrJuO6TZgy5M9wACtkBs6qcegWyP+ioO6/SPC0j+kGkOx2WljpqiaAf8izzJs/gaO/a4NB+bBv2AfmIP8brQpjXjO3aPH4HIk2uQxBMK1ex30fKOnlpvQfEuu9/Wrw1pd/n1L2CwYb6o8kWCNfXeW5BJcESxO1bBZC3ODoQRRIy8Wj7CnwtsZR5FIF3J410QNHzfv0SD1jJFxLAP4f4AEhwWGTSwweNKzUS8Dkp0Rcq4R7C7Ry/NcmDVkVX58Hklra7ODIzgsSskWb//ASlw6pLDJIv9sGWSC+R+pGQ43BF0gZFOO5yuEtREXERu5C1L7/qQ+qO+Igq6PajIpjwM5c4dyRVjKwfsPZzWkVyJgHDCmS34fOOtWUR9UEQtVirJ1oAmdMEf+uFIS/5QqIEKG/45Q5jvq+gLU0qWYWz5XrFkICAHi/OF58dtxIDp1jmztEoiMtdxzlkPBHYYn30UtO5zv74FrRU2QwD4apVVkihEennE3Was5AD4Vu0LlNl0a/npyjqNEDjfnjkNgGvSXvmKOoLNAG7GSDj/V6atc+QOi8VxTqf7IW1e+0C0yWfKNDSshce1DK4hjVeVjk0aqQ6McXC2o+RpzjJhyWbZv7ru1bKIMAWfEmPtmOtrmKzhlu3lcDO+GGaYS7vYCaokODCXAUGinIg3QDCyaV6P7x/T35iBPRF4A9dTHDT8oa09/bViaEp/6FC8JXPAE39d6K03vARP4QCzeaf29x78a884dwl6IGr9YPlKWfjtTra7ClIQ15/iay83BqRdaQpl3m/vMHiUCOvWvqyhzc2TiAfRYeYh7hhUEtVe0QX2beptpI3AFxNqJwJtTjK87I67ekGWCJAHs/xp+r0y4MOxvNQeDKxEjcjJWb3cn0DoC8MYgyBaRXp7LeoVqic7y4C9hmrlYr6EpCcgX92bczGJCdIrY3ri2/+SW7h325u0DohmkePB4kYcKXJBAvHk+HQCN/lcQQASACzC+/91hqRF3c8kaDZPF7arrohJjHbGJ2QC0SJvFw48JgcOwmJIHBOaPbZrhNasdLV+44v1jTLP/HkgMvpFJWKFGj2vRgoEp8ksva12ZVXafvmwjK7UltmlhNAdkuockBt2UrKhYRAQZT0gm6h9eFmkU=",
  "signature": "sfPwMYcYWYMFRT4vzzZCz5d8r9CODFvjtPMSNN+VM9E1jVGMBfHXMx4NurMOiwdxujBVtHsCknOGyuBtwL3QOw==",
  "deviceId": "d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2",
  "updatedAt": "2030-01-05T09:30:01Z"
}
```

## Item routes

### `GET /v2/items`

The current envelope of every item, tombstones included. The server cannot tell which ones are tombstones. No request body.

Answer 200, a page with one stored envelope for each item:

```json
{ "items": [ { "itemId": "699a5395fa7245554ed33352ee3584864ad3a29574fec2543be445121d515273", "revision": 1, "keyEpoch": 1, "keyHash": "8de20f6a7cbb2c6b87efcb821f7207c986f1d0b8b57c8833b041abce594bae7d", "nonce": "QEFCQ0RFRkdISUpL", "tag": "FSRyNKGRN7tX71lCYDXmCA==", "ciphertext": "uXbb7iIbpH9wCGIE...", "signature": "YSVQU3dmV0XEfEnLTMv3Iixe+T/2g0wCdp9WAAexEauy1+gP+IJBBItdHb6Y5rYhAfQdvkmiB0nxPjYfa9BBhA==", "deviceId": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "updatedAt": "2030-01-05T09:30:01Z" } ],
  "next": null }
```

Statuses: 200, 400, 401, 403, 429, 500, 503.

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

Statuses: 200, 400, 401, 403, 409, 413, 429, 500, 503, 507.

### `GET /v2/items/:itemId/history`

Every envelope ever stored for the item, the current one included: revisions, kept envelopes, and the conflict envelopes of removed devices. Each has its `entry` number. Entry numbers only grow, over all items together, and the list is in their order. No request body. An item the server does not know gives an empty list.

Answer 200, a page:

```json
{ "entries": [ { "entry": 41, "envelope": { "itemId": "699a5395fa7245554ed33352ee3584864ad3a29574fec2543be445121d515273", "revision": 1, "keyEpoch": 1, "keyHash": "8de20f6a7cbb2c6b87efcb821f7207c986f1d0b8b57c8833b041abce594bae7d", "nonce": "QEFCQ0RFRkdISUpL", "tag": "FSRyNKGRN7tX71lCYDXmCA==", "ciphertext": "uXbb7iIbpH9wCGIE...", "signature": "YSVQU3dmV0XEfEnLTMv3Iixe+T/2g0wCdp9WAAexEauy1+gP+IJBBItdHb6Y5rYhAfQdvkmiB0nxPjYfa9BBhA==", "deviceId": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "updatedAt": "2030-01-05T09:30:01Z" } } ],
  "next": null }
```

Statuses: 200, 400, 401, 403, 429, 500, 503.

### `POST /v2/items/:itemId/kept`

Adds kept envelopes to the history and changes no current revision. The server need not know the item. An envelope with another revision than 0 is a 400. Sending a content twice stores two entries, which does no harm.

```json
{ "envelopes": [ { "itemId": "699a5395fa7245554ed33352ee3584864ad3a29574fec2543be445121d515273", "revision": 0, "keyEpoch": 1, "keyHash": "8de20f6a7cbb2c6b87efcb821f7207c986f1d0b8b57c8833b041abce594bae7d", "nonce": "UFFSU1RVVldYWVpb", "tag": "wNDrXYaDWG7deCg0hyioOQ==", "ciphertext": "yoLOfUNCFnkWNTg2...", "signature": "o/cYPfSOE6wfffNGwAO/L4N+wf1ohEHL4DHpvnELGoXjHnb8gpXOX+WpvcgyczGNl1LKrVVd7wL2TN3GMQ6O7Q==" } ] }
```

Answer 200, in the order of the request: `{ "entries": [ 42 ] }`

Statuses: 200, 400, 401, 403, 413, 429, 500, 503, 507.

## List and device routes

### `GET /v2/health`

Tells that the server runs, and nothing else. No request body.

Answer 200: `{ "ok": true }`

Statuses: 200, 500, 503.

### `POST /v2/first`

Stores the first list. It needs the admin token. The signature must fit the `ownerKey` inside, `version` must be 1, `members` must have one entry, and `former` and `vouched` must be empty, else 400. From then on the server knows the owner's public key.

This list stands in full. It is signed with the owner key shown under "Keys". Its `listHash` is `94c8973ea2f3ff3297ae438408b7ff9d796262c7aa40271fbec799cc598ec707`:

```json
{ "list": "eyJmb3JtYXQiOjIsInZhdWx0SWQiOiJhMGExYTJhM2E0YTVhNmE3YThhOWFhYWJhY2FkYWVhZiIsInZlcnNpb24iOjEsIm93bmVyS2V5IjoiTUZrd0V3WUhLb1pJemowQ0FRWUlLb1pJemowREFRY0RRZ0FFVVZ3OWJybmpscmtFMC83S2YxVDl6UXpCNlplL04xM0tVVnJRcHNPMEExOUZOcjQ2VVBNWSsvbWxSMWtDb2lGUUsrOE5WK0NNVTdMTUNsYnhmWitUVkE9PSIsIm1lbWJlcnMiOlt7ImRldmljZUlkIjoiZDFkMWQxZDFkMWQxZDFkMWQxZDFkMWQxZDFkMWQxZDEiLCJuYW1lIjoiZGV2aWNlLW9uZSIsInB1YmxpY0tleSI6ImFnZTFtYWRldXBrZXlvZmRldmljZW9uZSIsInNpZ25pbmdLZXkiOiJNRmt3RXdZSEtvWkl6ajBDQVFZSUtvWkl6ajBEQVFjRFFnQUUrYVJ2b2lyc0dDclZUVTE0STFZT204VFlhYm1xS1BJL3ppSVc2U2NnTXNDNzNuRVc3VGcwUU9RSG5vNWE2aXMwOWZ5RTFxcmNHMnRwM1ZMcmtsa2RsZz09IiwidG9rZW5IYXNoIjoiYzU3Y2MzYjU1ZDM5ZjlhNmY3NzJmNTA4ZTM4MjFlMGEyODA4MjIzNTJjMGQwZjBkMjU5ZmJhNjNiNzRkYTlhMCIsImtleXMiOiJiV0ZrWlMxMWNDQmhaMlVnWm1sc1pTQXgifV0sImZvcm1lciI6W10sInZvdWNoZWQiOltdfQ==",
  "signature": "5yrIavKgFxr5FkVSNP0ze+QZsYiRxMCJ4cIVZe1Ts1+O7p3zQlG9OVbms32HJyEKQXEyp1j0B8ztoTGZrR8SKA==" }
```

Answer 200: `{ "listHash": "94c8973ea2f3ff3297ae438408b7ff9d796262c7aa40271fbec799cc598ec707" }`

Answer 409: `{ "error": "conflict" }`, as soon as the server holds a list, whatever the token.

Statuses: 200, 400, 401, 409, 413, 429, 500, 503.

### `GET /v2/list`

The list that counts on the server, and the stops. No request body. A stopped member can read it too.

Answer 200:

```json
{ "list": "eyJmb3JtYXQiOjIsInZhdWx0SWQiOiJhMGExYTJh...",
  "signature": "JDgjpSSJo1QWQCf7awsu/R3Uq/iaKpJrl4FJAg3G0RthNQQSfpJj1Rzp8jjR0mCIPALrNKWuO/UqtnmRPnAHvA==",
  "stops": [ { "deviceId": "d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2", "stoppedBy": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "stoppedAt": "2030-01-06T08:00:00Z" } ] }
```

Statuses: 200, 401, 429, 500, 503.

### `PUT /v2/list`

Makes a list the one that counts. It needs no token, because the owner's signature is the proof. So a device that a restored server has forgotten can bring the list that names it. The body holds `list`, `signature` and, for a new list, `madeFrom`: the `listHash` of the list it was made from. A device that brings a list it already had leaves `madeFrom` out.

The list is the one shown under "The list". Its `listHash` is `16aa1bde48bce8e97284effdef6c94dc04fbae8a5e2be0672e1673bdecce5c07`:

```json
{ "list": "eyJmb3JtYXQiOjIsInZhdWx0SWQiOiJhMGExYTJh...",
  "signature": "JDgjpSSJo1QWQCf7awsu/R3Uq/iaKpJrl4FJAg3G0RthNQQSfpJj1Rzp8jjR0mCIPALrNKWuO/UqtnmRPnAHvA==",
  "madeFrom": "94c8973ea2f3ff3297ae438408b7ff9d796262c7aa40271fbec799cc598ec707" }
```

The server checks in this order, after 413 and the 400 for a body that is not JSON or not base64:

1. It holds no list: 404.
2. The signature is wrong: 401 or 429.
3. The list is not right in another way: 400, or 409 `too-many-devices` for more than ten members. Before that, a `madeFrom` that is given and is no hash gives 400, also with the list that counts already.
4. It is the list that counts already: 200, and nothing changes.
5. `madeFrom` is given and is not the `listHash` of the list that counts: 409 `conflict`.
6. The list is not greater than the one that counts: 409 `conflict`.

Else, in one transaction, the list counts, the stops end that lack one of their two devices among its members, and for each device that is a member no more the health report is deleted and the open conflict envelopes move into the history of their items.

Answer 200: `{ "listHash": "16aa1bde48bce8e97284effdef6c94dc04fbae8a5e2be0672e1673bdecce5c07" }`. After a 409 the device reads `GET /v2/list`.

Statuses: 200, 400, 401, 404, 409, 413, 429, 500, 503.

### `POST /v2/invites`

Announces an invite. The server stores the ID, the time and the device. The code is never sent.

```json
{ "inviteId": "08352beb8e2c2e15770b23fa66cb9c17" }
```

Answer 200: `{ "expiresAt": "2030-01-05T09:40:00Z" }`. Answer 409 `conflict`: the server has an invite with this ID. Answer 409 `too-many-invites`: this device has ten live ones. An invite ends after 10 minutes, and when the member that made it leaves the list. The server deletes it then, with its join.

Statuses: 200, 400, 401, 403, 409, 413, 429, 500, 503.

### `POST /v2/join`

A new device asks to join.

```json
{
  "inviteId": "08352beb8e2c2e15770b23fa66cb9c17",
  "name": "device-two",
  "publicKey": "age1madeupkeyofdevicetwo",
  "signingKey": "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEHxQBRr+xslH4T03b4NTNz9d6/ZhKlSDjV5QCH4MSu57smVoIsfp3BN89zAtQqWZSY/t3Eflfn4pEnFCW5HyJKw==",
  "tokenHash": "9d7032a81a4759803fd46d974e594bcd4f7a3b8a5c07270e58e9e12c14fd4cf0",
  "hmac": "9019854c2a59b41267ce45794abdfc1d4a86645e57ee098acb442262fc5e1f7f"
}
```

Answer 200: `{ "state": "waiting" }`. The same body sent again gives the same answer. Answer 404: the invite is unknown, expired or used by another join, without saying which.

Statuses: 200, 400, 404, 413, 500, 503.

### `GET /v2/join/:id`

The new device waits for its list. `:id` is the invite ID. No request body.

Answer 200 while the invite lives: `{ "state": "open" }`, `{ "state": "waiting" }` or `{ "state": "done" }`. `open` means that no device has used the invite yet, and `done` that the list has a member with the `tokenHash` of the join. Answer 404: the invite is unknown or expired.

Statuses: 200, 404, 500, 503.

### `GET /v2/joins`

The joins of live invites that the calling device made, but for those that are done. No request body.

Answer 200:

```json
{ "joins": [ { "inviteId": "08352beb8e2c2e15770b23fa66cb9c17", "name": "device-two", "publicKey": "age1madeupkeyofdevicetwo",
  "signingKey": "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEHxQBRr+xslH4T03b4NTNz9d6/ZhKlSDjV5QCH4MSu57smVoIsfp3BN89zAtQqWZSY/t3Eflfn4pEnFCW5HyJKw==",
  "tokenHash": "9d7032a81a4759803fd46d974e594bcd4f7a3b8a5c07270e58e9e12c14fd4cf0", "hmac": "9019854c2a59b41267ce45794abdfc1d4a86645e57ee098acb442262fc5e1f7f", "askedAt": "2030-01-05T09:31:00Z" } ] }
```

Statuses: 200, 401, 403, 429, 500, 503.

### `POST /v2/devices/:id/stop`

Stops a member, see "Stopping a device". No request body. The server stores one stop for each pair of `:id` and calling device.

Answer 200: `{ "stoppedAt": "2030-01-06T08:00:00Z" }`. When the caller has stopped this device before, the time stays that of the first stop. Answer 400: `:id` is the caller. Answer 404: `:id` is no member.

Statuses: 200, 400, 401, 403, 404, 429, 500, 503.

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

`level` is `ok`, `note` or `bad`. The server can read this report, so no text in it holds a value, or the name or project of a secret. `recoveryFingerprint` is null on a device without a recovery key. The server stores these fields and no other. A field that is missing or of another type, and two checks of one name, in whatever case, give 400, because every device reads the report. So does a `deviceId` that is not the ID in the path. `at` and each `since` have exactly the form of the example, with whole seconds and `Z`, and name a time that exists. `since` is never null. The name and the text of a check can hold every control character but NUL, those that steer a terminal too, so whoever prints them masks these. The `name` of the report is what the device calls itself. The list says who it is.

Answer 200: `{ "ok": true }`. Answer 403: the ID in the path is not the caller's.

Statuses: 200, 400, 401, 403, 413, 429, 500, 503.

### `GET /v2/status`

The last report of each member that has sent one, the health file of the machine the server runs on, and in `stored` how much of its room the calling device has used. A device says so from 80 percent on. `server` is null when that file is missing or unreadable, has more than 1 MB (1,048,576 bytes) or lacks the form of the example. No request body.

Answer 200:

```json
{
  "devices": [ { "deviceId": "d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1", "name": "device-one", "at": "2030-01-05T09:35:00Z",
    "recoveryFingerprint": "0011223344556677", "checks": [] } ],
  "server": { "at": "2030-01-05T09:34:00Z", "checks": [ { "name": "server", "level": "ok", "since": "2030-01-05T09:00:00Z", "text": "answers" } ] },
  "stored": { "bytes": 2096, "newItems": 1 }
}
```

Statuses: 200, 401, 403, 429, 500, 503.

### `PUT /v2/conflicts/:itemId`

Stores the calling device's own open conflict for the item, in place of the one it stored before. The body holds one conflict envelope. The server sees the item ID and the device, and neither name nor choices.

```json
{ "envelope": { "itemId": "699a5395fa7245554ed33352ee3584864ad3a29574fec2543be445121d515273", "revision": 0, "keyEpoch": 2, "keyHash": "36f4e5f47709e9b9815f80b5ed01d8a199ccdde8b50d7411393343ac2ecbb710", "nonce": "cHFyc3R1dnd4eXp7", "tag": "2Fyf1DhMQaPkFCtOdU4pdQ==", "ciphertext": "Yth3kBEBEK9wzRUm...", "signature": "sfPwMYcYWYMFRT4vzzZCz5d8r9CODFvjtPMSNN+VM9E1jVGMBfHXMx4NurMOiwdxujBVtHsCknOGyuBtwL3QOw==" } }
```

Answer 200: `{ "ok": true }`. Answer 403: the envelope names another device.

Statuses: 200, 400, 401, 403, 413, 429, 500, 503, 507.

### `DELETE /v2/conflicts/:itemId`

Clears the calling device's own conflict for the item. The token says whose, so no request can clear the conflict of another device. A `deviceId` in the query that is not the caller's is a 403. No request body.

Answer 200: `{ "ok": true }`, also when there was none.

Statuses: 200, 400, 401, 403, 429, 500, 503.

### `GET /v2/conflicts`

The open conflicts of all members. No request body.

Answer 200, a page:

```json
{ "conflicts": [ { "itemId": "699a5395fa7245554ed33352ee3584864ad3a29574fec2543be445121d515273", "deviceId": "d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2",
  "envelope": { "itemId": "699a5395fa7245554ed33352ee3584864ad3a29574fec2543be445121d515273", "revision": 0, "keyEpoch": 2, "keyHash": "36f4e5f47709e9b9815f80b5ed01d8a199ccdde8b50d7411393343ac2ecbb710", "nonce": "cHFyc3R1dnd4eXp7", "tag": "2Fyf1DhMQaPkFCtOdU4pdQ==", "ciphertext": "Yth3kBEBEK9wzRUm...", "signature": "sfPwMYcYWYMFRT4vzzZCz5d8r9CODFvjtPMSNN+VM9E1jVGMBfHXMx4NurMOiwdxujBVtHsCknOGyuBtwL3QOw==", "deviceId": "d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2", "updatedAt": "2030-01-05T09:30:01Z" } } ],
  "next": null }
```

Statuses: 200, 400, 401, 403, 429, 500, 503.

## Revisions and history

- **Order.** The revision of a new envelope is one above the stored one, 1 where the server has none. The stored revision counts even when its envelope does not open. A revision that this device saw before and that the server does not hold now does not count, so a false or lost number stops nothing. When the stored revision is the highest number there is, the device names the item and sends nothing.
- **Compare and store.** The server compares `expectedRevision` and stores in one transaction. Of several writers with the same `expectedRevision`, one wins. Within one database no revision number of an item is used twice, also after a removal.
- **History.** No envelope in the history is ever changed or deleted by a request. A reader opens each as its own kind. The choices of a conflict envelope count as known values, and settle nothing.
- **Lost answers.** A device that finds the `recordId` of its own change in a revision (kind `item`) of the item's history, with the `base` of that change's content, counts the change as accepted, when the table under "What a signature is worth" lets that revision accept a record. It never sends it again, whatever is current by now. The same `recordId` with another content accepts nothing, because any holder of the vault key can copy it. After `POST /v2/first` a device asks `GET /v2/list` with its new token: 200 means that the list was stored. For an invite whose answer was lost, it makes a new code. All other requests can be sent again as they are.
- **Keeping the loser.** `alsoKeep` puts values that the history does not hold in an envelope that opens there, in the same transaction as the revision that takes their place. What does not fit into that request goes there before it, with `POST /v2/items/:itemId/kept`, in as many requests as it needs.
- **Keeping what was found.** A content whose value is known and whose notes alone are unknown goes into the history by itself, with `POST /v2/items/:itemId/kept`, before the device writes over it. It opens no conflict.

## What a device sends

**Only recorded changes become revisions.** A save, a removal, a named restore, bringing back an earlier value and a pick each write a change record with an ID first, then the value, then the notes in the vault, then the entry in the manifest. The vault itself is never a source of revisions. The oldest open record of an item goes first. All items of the vault are synced but `tools.StrongboxSelfTest`, in any spelling. An item of that name on the server is passed over.

- A note that a change does not give keeps what the device holds, and an empty one clears it. A pick, a restore and bringing back give every note. A change without a value changes notes only.
- A record holds the new content and the content before it. That is what the store really holds, read anew, and never what another record says.
- Before a new change, the write of the newest open record is finished when the device holds what a stop between its steps leaves: the content before, or the new value with no notes in the vault or the new ones, or no value after a removal, each beside the manifest entry from before. Where no value was there before, that entry is missing or the new one. Anything else was written past Strongbox, stays, and is the content before the new change.
- When that write is refused, the new change is made all the same.
- On a device that has not joined, a record is done when the vault and the manifest hold it, unless an open record of the item waits.

**A content without the form**, such as one that is too large, is refused when it is saved, before its record is made. The device can hold one all the same, for example when it was written past Strongbox. It names the item and shows that content, whether it stands in the vault, in a record or in a conflict. Until a person discards it, the device sends no revision and no kept envelope of this item, and its conflict envelope leaves the content out. Discarding takes this content away and nothing else. While the item has an open conflict, its sets and removals join that first. When a record goes with it, the record after it takes over what that one was based on, and every other value in it is known or kept in a conflict. The vault gets what belongs there, which is choice 0 when the conflict closes with it. All of that is one step with a plan.

**Every run compares every item.** A device fetches all envelopes, and the history of each item that is not as last seen, has an open record or conflict, or is held on the device otherwise than the server has it.

For each item a device remembers the revision and `envelopeHash` it last saw, and the `base` and `valueBase` of every revision it took or sent, with their revision and `envelopeHash`. It also remembers who made the envelope it last saw, its `updatedAt`, and which of the hashes that it keeps as vouched for stood in the history then. An item whose current envelope does not open or does not count is skipped before this point, and its records wait. The states of the server, first match wins:

- **Rewound:** the server's revision is below the one this device last saw, or the server's history does not hold the same envelope.
- **Nothing:** no envelope, and this device never saw one.
- **As last seen**, **newer value**, **newer tombstone**.

A record is a set, a removal or a **pick**, which decides a conflict. It is based on the envelope last seen when it was made, and the `envelopeHash` tells whether that is still the last seen one, not the revision. A record that follows another open one of the item is based on the revision that accepted that one, or on the server's when that one was `equal`. A record that was accepted is handled before this table is asked: its revision becomes the last seen, but never a lower one than before.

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
| `take` | The server's content goes to the device, and its revision becomes the last seen |
| `send` | `PUT` with the next revision. A 409 is an ordinary answer: the device reads the history of the item again, and the table is asked with the envelope that the answer holds. After three of them for one item in a run its records wait for the next run, and the device names the item |
| `equal` | Both sides agree. The server's revision becomes the last seen, and nothing is sent. Where the server has nothing, the last seen becomes 0 |
| `conflict` | Both contents are kept, and a person picks. On a rewound item the server's revision becomes the last seen |
| `ask-again` | The pick is not sent. Its values stay an open conflict, and the person is asked again |

- While an item has an open conflict, a set or a removal joins it and is not sent. On a rewound item the server's revision becomes the last seen then too, because the record is the newer choice of the person.
- Without a record, "same content" for a rewound item compares the server with what the device holds. Where the device holds no value, that is a removal if it last saw a tombstone. If the device merely lost the item, the server's value is put back.
- A content that is missing, in a vault or in an answer, is never taken for a removal.

**Known contents.** A content is known when it stands among the revisions this device took or sent whose envelopes the server's history holds now, in the server's history, in an open record or in the item's open conflict. Its value is known when its `valueBase` stands there. In the history that takes an envelope that opens, whether or not it counts. A revision whose envelope the history lacks stays on the device's own list, because the server may only hide it, and makes nothing known until it is there again.

**What goes along.** When a record is dropped or a content is written over, each value in it is known apart from that record, or is kept in a conflict. Therefore:

- A record remembers what the device held before the change. If that is not known otherwise, it goes along in `alsoKeep`.
- An unknown value that was written past Strongbox is not sent as a revision. It becomes an open conflict.
- A known value with unknown notes goes into the history by itself, as a kept envelope.

**What a device holds in the end.** After its records and conflicts, each item is made equal, notes and manifest entry included, to what belongs on the device: the content of its newest open record, else the kept value that is in force, else the server's content.

- A known content is written over.
- An unknown content goes where "What goes along" says.
- Where the server has nothing under the name and no kept value is in force, the device keeps what it holds.

**One step for one item.** What a run changes on the device for one item, up to the next revision that it has to send, is one step: the vault entry with its notes and its manifest entry, the last seen, the conflict and the records that are done. Kept envelopes that the step needs are sent first, and when they cannot be, nothing of it happens. Then, under the lock that every change of the vault takes, and in which no request is made, the device checks that the item is as the run read it, and else looks at it anew. It writes a **plan** with each part as it was and as it becomes, carries it out, the last seen last, and removes it. The two times are not compared. Each write to the vault names what it expects to find, and when it finds something else, the plan does not fit.

Whoever takes the lock next, for a save, a pick, a run, a new list, joining, leaving or discarding, first finishes each plan that is there. Doing it twice gives the same. When a part is neither as it was nor as it becomes, nor a vault entry written in part, a writer past Strongbox or a backup changed it, and the plan does not fit. It is dropped: only its kept values join the conflict, and the next run looks at the item anew. They join as older kept values: what is in force does not change, and a conflict that opens this way has no mark for picks until the next comparison. A plan names its vault, and it is kept and encrypted like the change records. A save needs none, because its record is one.

**Nothing of one item holds up anything else.** The vault, the manifest or a full disk can refuse a write, once or each time. The plan is then dropped in the same way, the device names the item, and the item waits for the next run. Where not even the kept values can be written, the plan stays, and its item waits with it. A record, a conflict or a plan that does not open stays too, and its item waits until a person discards it. Other items, a new list, joining and leaving go on.

**A person decides about what was shown.** A person who is shown an item is shown every content that the device then has of it, or how many are left out: in the vault, in the open records, in the conflict, and the last seen. A value behind a click is visible, one that is only counted is not. The last seen is never only counted: when its content is not visible, the device says that the server has another value, or that the item was removed there. What the device holds, which is the content of its newest open record, else that of the vault, is always visible. The decision brings back the `base` of all of them, also of those only counted, which of them were visible, and the `envelopeHash` of the last seen. A device that has not joined compares the contents themselves. Under the lock, once the plans are finished and before a record is made, the device compares. Nothing is written, and the person is shown the item again, in three cases: the device has a content that is not among them, another envelope is the last seen now and its content was not visible, or what the device holds now was not visible. A save that was made from nothing shown goes over what the device holds.

| A person | Is shown | The decision is compared with |
|---|---|---|
| Picks, changes or removes something shown, or brings an earlier value back | The item, as above | The item as it is now, as above |
| Picks on an item whose current envelope does not open or does not count, or sets it aside | The item, the choices and that envelope | The item, the choices and the `envelopeHash` that the run finds |
| Discards something | That content, or that a file does not open | Nothing else: what was not shown stays |
| Puts back a backup | What the device and the backup have of each item | Each item by itself, as a change |
| Removes or stops a device | Its name and ID | The ID, because another device can have its name |
| Adds a device | The name in a join whose HMAC fits | That join, with its keys and token hash |

## Conflicts

A device stores each of its open conflicts with `PUT /v2/conflicts/:itemId` and clears it with `DELETE` once it is closed. After each run the server holds the same conflicts of this device as the device itself, but for one that does not open on the device: its envelope on the server stays. When a person discards such a conflict, a run reads that envelope first, and without an answer nothing is discarded. A device that has not joined discards it without asking. When it opens, its choice 0 stays choice 0 and the others become older kept values. The server's content is in force then, and the conflict has no mark for picks until the next comparison. Before choice 0 is replaced, a value in it that the history of the item does not hold in an envelope that opens becomes a kept value.

**In force** on a device is the server's content, or the newest of these kept values: the content that the action `conflict` kept, a set or a removal that joined the conflict, a value written past Strongbox where the server has nothing under the name, and after leaving the content of that server when it was in force. The values of a dropped plan, and those read back for a discarded conflict, are not among these. When that kept value closes, the server's content is in force again, also when an older one stays open.

When not all choices find a place in the envelope, the oldest kept values are left out. They stay open on their device, which says how many there are, and they are shown once the others are settled.

The server can still show the conflict of a device that is former here, for example after a restore. Each of its choices is shown as written by a removed device, and none of them is the default. A removal is never the default choice, in any conflict.

Any device can settle the conflict of any other. It runs the item and then shows the choices. Choice 0 is what the server has then, whatever the envelope says, and what this device has of the item besides, such as an open record or a conflict of its own, gives further choices. At most 100 are shown, and the device says how many more there are. What it holds itself is always among those shown. The pick is an ordinary change: a new revision with the chosen content, a removal included. Its `settles` holds the `base` of every choice the person saw, the chosen one included, and `alsoKeep` holds those of the others that the history of the item does not hold in an envelope that opens. A removal holds no value and need not be kept.

A device closes a kept value when it equals the server's content, or when a pick settled it. For that, two things must hold: its `base` stands in `settles` of a revision above the one up to which the device has looked for picks, and the history of the item holds the same content. The history holds it as an item, a kept envelope or a choice of a conflict envelope that opens, whether or not it counts. A kept removal holds no value and needs no place in the history. A kept value that the history lacks stays open. Only `settles` in payloads of kind `item` counts, and only when the table under "What a signature is worth" lets that revision settle. That mark starts at the server's revision when the conflict opens, 0 where the server has nothing. After each comparison it becomes the server's revision. A conflict without a mark closes nothing by picks. For a rewound item it starts at the highest revision this device took or sent whose envelope the server's history still holds, 0 for none, also when the conflict was open before. When no kept value is left, the conflict is closed.

### An envelope that does not open

Any valid token can store an envelope that no device can open, and it stays the current one after the token is dead. A person decides what takes its place:

- The device's conflict list shows the item as unreadable on the server, and no other pick is made on it. The choices are those that a run found. Sending a pick or setting the item aside is a run of its own. When that run finds another envelope, finds that the envelope opens and counts, or finds a choice that was neither shown nor counted then, it sends nothing, and the person is asked again.
- It says that the server's value could not be read and may be newer than this device's, and gives the date of this device's value, its `lastRotated`. The device may merely lack the key. Devices that could open the newer value take a pick like any other newer value, without a question.
- The same goes for a current envelope that opens and does not count. The conflict list then says that a removed device wrote it, and gives the date of this device's value. The envelope stays readable in the history, marked with its maker.
- The choices are these, each content once:
  1. this device's own side: the content of its newest open record, a removal included, else the value it holds, else a removal if it last saw a tombstone
  2. the content of the highest revision in the history that opens and counts, whatever this device last saw, with its maker and its `updatedAt`. When a lying server let two have that number, both
  3. the choices of this device's open conflict of the item, and what else it has of the item
  4. what opens and does not count: the current envelope, then every other revision in the history that is not below that of 2, the earliest first. Each is marked as written by a removed device, and none is the default. That holds for a content of 1 to 3 too when it stands here. When nothing else is there, a removal comes before them, and it is not the default either.
- At most 100 choices are shown, and the device says how many more there are. Those of 3 stay open, and those of 4 stand in the history.
- Without any of these the device offers no choice. It lists the item by its ID, and a person can set it aside. It then leaves the conflict list of this device and is no fault. Nothing is sent, the envelope stays on the server, and the item comes back when another envelope takes its place, when it opens, or when there is something to choose, such as a value saved since. The device remembers the `envelopeHash` for this.
- A pick writes the chosen content as an ordinary revision, with `settles` and `alsoKeep` as above and `expectedRevision` set to the revision that is shown this way. The table under "What a device sends" is not asked for it. Once stored, it is taken like any newer value, in one step. An open record that was there when the choices were shown is done with it when its content stands in `settles`. After a 409 nothing is stored and the person is asked again.
- Each device finds this by itself. It is no conflict envelope.

## Joining and leaving a vault with content

A device that has joined makes a record based on nothing for each item in its vault that has no open record, and the table above does the rest: the same content is `equal`, and another content or a tombstone is a `conflict`. So an item that was removed while a device was away is never sent again by itself. An item gets this record before anything else happens to it, and the device remembers which still lack one.

A device that leaves asks the server nothing. It keeps its vault, its open records, which are then based on nothing, and its conflicts. The server's content in such a conflict becomes one of the kept values, a removal only when it was in force, and it stays in force when it was. The mark up to which the device has looked for picks is cleared. Its token, its keys and its list serve no longer. They go last, so a leaving that broke off is done again. A record or conflict that cannot be written stays as it was. The first comparison after joining sets that mark to the server's revision. A new join gives a new device ID and new key pairs. The old ID stays a member until a list removes it. When no member is left that can add the device, it begins a new vault. When the device joins another vault, its items have other IDs there, and so do its conflicts.

The history does not come along into a new vault, and a device that has left holds no key to the old one. So a person brings back what they want from the history before the last device leaves.

## A restored database

- **The list.** The first device that has a greater list than the restored one brings it. From then on the server knows every member again, also those added since the backup, and none that was removed since. Until then the token of a device that was removed since the backup works again.
- **A list made from the restored one** before a greater one was brought lacks what the lost lists held. "The start of each run", points 4 and 5, finds that. A device that only a lost list has as a member leaves and joins again.
- **Stops.** Those made since the backup are gone.
- **History.** What only the history held since the backup is gone, such as a value that a pick did not choose.
- **Items.** Each device notices for each item by itself that the server was rewound. The table under "What a device sends" says what follows.

## What the protocol guarantees, and by which rule

| Guarantee | Rule |
|---|---|
| Nobody becomes a member, stays one or brings a vault key without the owner key | "The list", signature; "Which list counts" |
| A device that was removed gets no new vault key, and an honest server refuses its token at once | "Making a list"; "Transport and sign-in", device token |
| A removal that one device knows of is not undone there, whatever list comes later | "What a device keeps", former here, and a list that is taken again; "The start of each run", point 4, and one run uses one list |
| What a device writes after its removal is taken by no device that has the new list | "What a signature is worth" |
| Once every member has the new list, a removed device can read nothing that is written | "The start of each run", point 4, one run uses one list, and a device seals with one key only |
| A removal is done or not done, wherever it is broken off | "Removing a device" |
| A stolen device cannot keep the owner from acting | "Making a list", point 2; "Stopping a device" |
| A removal fits into its request, whatever the members did before | "Making a list", a removal always fits |
| Nobody shuts a member or the owner's list out by failing to sign in | "Transport and sign-in", failed sign-ins |
| No device uses up the room of another | "Transport and sign-in", room of a device |
| A new device joins the owner's vault and no other, and nobody else gets in with its invite | "Adding a device", the HMAC and the second half of the code |
| What a server said while it lied stops nothing once it is honest again | "Which list counts"; "Revisions and history", order |
| A value cannot be passed off as another item, revision or vault | "Envelope", associated data |
| An envelope has one content on every device, and comes from the device it names | "Envelope", `keyHash` and `signature` |
| An older state of the server replaces nothing on a device that saw a newer one | "What a device sends", rewound |
| A pick, whoever made it, closes no value that the history lacks | "Conflicts" |
| A decision of a person replaces no value that the device can read without showing it or saying that it is there | "What a device sends", a person decides about what was shown |
| A change that was not sent yet is not overwritten | "What a device sends", the table and known contents |
| No item keeps another one, a list, joining or leaving from going on | "What a device sends", nothing of one item holds up anything else |
| Nothing is overwritten silently, as long as the server is honest | "Revisions and history", compare and store; "What a device sends", the table and one step for one item |
| A removal of an item is remembered, and no revision number is used twice | "Revisions and history", compare and store |
| The server and the proxy cannot read names, projects or values of secrets | "Item ID", "Envelope" |
| Stored data offers no passphrase to guess, because every key is random | "Keys" |
| Every item is synced, without being marked | "What a device sends", every run compares every item |
| The admin token stands in no log and no file of the server | "Transport and sign-in", admin token |

## Limits

What a dishonest server can do:

- The server, or someone who controls it or the proxy, can withhold news, show a brand-new device an old state of the items, ignore a stop, and refuse service.
- It can withhold a new list from some devices. They go on with the old key, which a removed device holds. When that device and the server work together, or the removed device is the server's own machine, it reads what they write until they get the list. Each device shows the version of its list, so a person can compare them. The way out is a new vault on another server.
- When it withholds a list from a device on which the owner then makes the next one, a removal has to be made whole with one more typing of the owner key.
- It can show two devices different states of an item. When one device changes the item on top of the older state and the server later shows both changes as one history, the higher revision is taken without a conflict. The server can then drop the other value from the history.
- It sees the list, item IDs, sizes, times, revision numbers, which key an envelope is sealed with, which device wrote what, and health reports.
- The proxy sees device tokens and could use them until the devices are removed. A token cannot open an envelope.
- A list that the owner signed and the server refused with 409 `conflict` can be brought without `madeFrom` by anyone who has it, until a greater one counts. It can bring back a device that the list that counts had removed.
- What it wrote into its own database stays there. A stored revision near the highest number there is leaves no number after it. The way out is a backup from before.

What a stolen device can do:

- Until it is removed: read everything, change any item, and stop the others, which the next list without it ends. With its token alone, someone can store envelopes that do not open, stop others, make invites that come to nothing, write a false health report, and replace or clear the device's open conflict.
- When it has stopped every other device, a quick stop is no longer possible. A removal is, with the sheet.
- What it changed before its removal, and what the removing device had read of it, is vouched for like any other content. The same goes on another device for what that one took before it had the new list. Earlier values are in the history.
- After its removal it keeps the keys and values it had. With `baseKey` it can test a guessed name against an item ID, also for later items. With the token of another device it can store envelopes that do not open, because their signature is wrong. Together with the server it can store envelopes with its own signature. They are shown to a person and never taken by a device that has the new list.
- What it stored stays on the server: up to 100 MB, with 1,000 new items. Every device reads it, which costs space and time, and takes the new items that open. New items that do not open are set aside on each device. To be rid of all of it takes a backup from before, or a new vault on a new database.
- When more than 2,000 envelopes of removed devices are still current, those without a place in `vouched` are asked about on each device that had not taken them, a new one too. Any member that writes such an item anew ends that.

The owner key:

- Whoever has it can make lists: remove every device, or add one of their own and give everyone a vault key they know. They cannot read what is there already. Devices then say that the list lacks keys they keep. The way out is a new vault with a new owner key.
- A device that someone else controls while the owner key is typed on it can take it. It is typed only on a device that the owner trusts.
- When every copy of the sheet is lost, no device can be added or removed. Syncing goes on, and a stop still works. The way out is a new vault: a member leaves, makes the first list on a new database, and the others leave and join.
- Whoever reads an invite code before the new device used it can join in its place within the 10 minutes. The owner sees the name before typing the key, and the right device then says that the invite is used.

What an honest device can miss:

- A device that slept through a removal, or from which the server withholds it, goes on trusting the removed device until it gets the list.
- A removal is forgotten when the server was restored to before it and no device names it any more, neither in its list nor among its former members, or only one that the list that counts does not know. After a restore the owner looks at the members and removes again whom they miss there.
- A device that has used up its own room stores nothing more. Its records and conflicts stay open on it. The way out is one list, made on another member, that removes it and adds it anew, with a new ID. When there is no other member, another device joins first.
- When a part of a device is damaged or put back from a backup, what only that part held since is lost: an open record, a kept value, the plan of a step that broke off, or a vault key whose list stands nowhere else. A change that is saved there before the next run can replace a newer content of the server without a question. That content stands in the history. A plan that is put back alone replaces nothing newer, but a value that was settled can be asked about again.
- A content without the form is not synced. The later changes of its item wait with it until a person discards it.
- An item whose current envelope no device can open, and for which no device has a side of its own, stays on the server. A person sets it aside on each device.

Bounds:

- A vault has at most ten members. Each time the owner key is typed, a list and its vault key are added for good. After the number of lists under "Making a list" none can be made that adds a device or changes nothing. Removals still fit, also one that brings in some 30 lists which the server had lost. From 900,000 bytes on, computed in the same way, a device that makes a list says how many bytes are left. The way out is a new vault.
- When the disk of the server is full, everything that stores gives 500, a list too. Members can fill 100 MB for each ID there ever was, so the server needs a disk with more.
- The server serves 800 connections at once, 20 of them for one address, and holds 64 MB of bodies, 12 MB of them for one address, and 64 MB of answers on their way, 12 MB of them for one address. The address is that of failed sign-ins. Beyond the 800, a connection waits, and when some hundred wait, one more gets none. Beyond the others, the answer is 503, and the body is not kept. Of the answers, only one to a `GET` with more than 16 KB counts and can become a 503. The answer to any other request is always sent, because the request may have stored something.
- A head has 30 seconds to arrive, a body 120 seconds, and an answer 120 seconds to be read, with at most 30 seconds between two parts. After that the server closes the connection. It drops a request whose client closed the connection, or its own side of it, before a route began to work on it.
- Whoever can reach the server can slow it down with requests, valid or not. It takes 40 addresses to use up its connections and 6 to use up its room for bodies, and devices wait or get 503 as long as that goes on. The 40 are for connections that stay. A connection that gets 503 because its address has its share can still last 2 seconds, so one address that opens hundreds each second can use them up too. The room for answers takes 6 addresses that read slowly, and the token of a member. A stopped member gets no large answer but the list, so its token is enough only when the list is large. As long as that goes on, devices get 503 for what has more than 16 KB. It ends within 120 seconds after a list removed that member. When the list itself has more than 16 KB, the removal can need the machine of the server, with the proxy stopped. An IPv6 address counts by its first 64 bits, and one home can have that many of them. The machine of the server reaches it without the proxy, so a list can be made there.
- `CF-Connecting-IP` is believed as it comes, because only the proxy and programs on the same machine can reach the server. Such a program can get around the count of failed sign-ins.
