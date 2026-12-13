# Third-Party Notices and Provenance for QuickShareCore

`QuickShareCore` adapts protocol, schema, and cryptographic handling from multiple upstream projects alongside original AndroidFileSync code. Retain all applicable copyright notices and license conditions when redistributing source or compiled binaries.

---

## 1. Upstream Protocol Reference: NearDrop

- **Repository:** https://github.com/grishka/NearDrop
- **Pinned Commit:** `add655c6c5a40b9ba03c0329b598f2817185f5a9`
- **License:** The Unlicense (Public Domain dedication)
- **Adapted Upstream Paths:**
  - `NearbyShare/NearbyConnectionManager.swift` (mDNS encoding/browsing, EndpointInfo format, QR token derivation)
  - `NearbyShare/NearbyConnection.swift` (TCP length framing, UKEY2 key derivation, SecureMessage AES-256-CBC + HMAC-SHA256, PayloadTransfer chunking, keep-alives)
  - `NearbyShare/InboundNearbyConnection.swift` (Receiver state machine and consent flow)
  - `NearbyShare/OutboundNearbyConnection.swift` (Sender state machine and chunked file transfer)
  - `NearbyShare/Data+Extensions.swift`, `NearbyShare/SymmetricKey+Extensions.swift`
  - `NearbyShare/ProtobufSource/*.proto` and generated `NearbyShare/Protobuf/*.pb.swift`

### The Unlicense

```text
This is free and unencumbered software released into the public domain.

Anyone is free to copy, modify, publish, use, compile, sell, or
distribute this software, either in source code form or as a compiled
binary, for any purpose, commercial or non-commercial, and by any
means.

In jurisdictions that recognize copyright laws, the author or authors
of this software dedicate any and all copyright interest in the
software to the public domain. We make this dedication for the benefit
of the public at large and to the detriment of our heirs and
successors. We intend this dedication to be an overt act of
relinquishment in perpetuity of all present and future rights to this
software under copyright law.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.
IN NO EVENT SHALL THE AUTHORS BE LIABLE FOR ANY CLAIM, DAMAGES OR
OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE,
ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR
OTHER DEALINGS IN THE SOFTWARE.

For more information, please refer to <http://unlicense.org/>
```

---

## 2. Google Nearby / UKEY2 / SecureMessage / SecureGCM Schemas

- **Source Files (`ProtobufSource/`):**
  - `device_to_device_messages.proto` (Copyright 2020 Google LLC)
  - `offline_wire_formats.proto` (Copyright 2020 Google LLC)
  - `securegcm.proto` (Copyright 2020 Google LLC)
  - `securemessage.proto` (Copyright 2020 Google LLC)
  - `sharing_enums.proto` (Copyright 2020 Google LLC)
  - `ukey.proto` (Copyright 2020 Google LLC)
  - `wire_format.proto` (Copyright 2023 Google LLC)
- **Generated Swift Files (`Sources/QuickShareCore/Generated/`):**
  - Pre-generated using `protoc-gen-swift` (`ProtobufAPIVersion_2`) and committed so builds do not require downloading schemas or running `protoc` per build.
- **License:** Apache License, Version 2.0

`wire_format.proto` and its checked-in Swift enum also include Google's current
`SHOULD_PROVISION` paired-key status (wire value 4), from
https://github.com/google/nearby/blob/main/sharing/proto/wire_format.proto.

### Reproducible Regeneration Command

When schema edits are needed, install pinned `protobuf` and `swift-protobuf` (`1.21.0`) tools and run from `AndroidFileSync/Packages/QuickShareCore/`:

```bash
protoc \
  --proto_path=ProtobufSource \
  --swift_out=Sources/QuickShareCore/Generated \
  ProtobufSource/*.proto
```

Verify that generated `ProtobufAPIVersion_2` matches the pinned `SwiftProtobuf` runtime version before committing updated `.pb.swift` files.

### Apache License 2.0 Notice

Licensed under the Apache License, Version 2.0 (the "License"); you may not use the `.proto` or generated `.pb.swift` files except in compliance with the License. You may obtain a copy of the License at <https://www.apache.org/licenses/LICENSE-2.0>. Unless required by applicable law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and limitations under the License.

---

## 3. Swift Package Dependencies

| Package | Version | Revision | Repository | License |
|---|---|---|---|---|
| `swift-protobuf` (`SwiftProtobuf`) | `1.21.0` | `0af9125c4eae12a4973fb66574c53a54962a9e1e` | https://github.com/apple/swift-protobuf.git | Apache License 2.0 |
| `SwiftECC` | `3.5.3` | `55493f0609f07b24bf6cd52b90898ed1cefb268e` | https://github.com/leif-ibsen/SwiftECC | MIT License |
| `BigInt` (transitive) | `1.9.0` | `47903c6b2dd2cb3b4484d4524676a2ca8723a871` | https://github.com/leif-ibsen/BigInt | MIT License |
| `ASN1` (transitive) | `2.0.3` | `555922e06f1835863d4c0143eb00d0097bcfc707` | https://github.com/leif-ibsen/ASN1 | MIT License |
