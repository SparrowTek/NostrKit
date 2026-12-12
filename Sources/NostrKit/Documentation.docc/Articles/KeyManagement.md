# Key Management

Where a Nostr key lives, and how an app uses one without spreading it around.

## Overview

A Nostr identity is a key pair. Whoever has the private key *is* that person, and unlike a password it can never be changed. An app has three choices, the best first:

1. **Do not hold the key.** A signer app holds it and signs what your app asks it to (NIP-46). See <doc:GettingStartedWithRemoteSigning>.
2. **Hold it in the Keychain**, behind the device's lock and, if the person wants, behind Face ID or Touch ID. That is ``SecureKeyStore``.
3. Hold it anywhere else. Don't.

The rest of your app need not know which it is: everything in NostrKit that writes takes a ``NostrSigner``.

## Creating and Importing Keys

A new key is random, or comes from a recovery phrase the person can write down (NIP-06):

```swift
let keyPair = try KeyPair.generate()

let (phrase, fromPhrase) = try NIP06.generateKeyPair()
print("Write these \(phrase.split(separator: " ").count) words down")
print("Your public key: \(try fromPhrase.publicKey.npub)")
```

An existing key arrives as an `nsec`, as 64 hexadecimal characters, or as a recovery phrase:

```swift
func keyPair(from input: String) throws -> KeyPair {
    let text = input.trimmingCharacters(in: .whitespacesAndNewlines)

    if text.hasPrefix("nsec1"), case .nsec(let privateKey) = try Bech32Entity(from: text) {
        return try KeyPair(privateKey: privateKey)
    }
    if text.contains(" ") {
        return try NIP06.deriveKeyPair(from: text)
    }
    return try KeyPair(privateKey: text)
}
```

Keys are shown to people in their bech32 forms. A public key may be shown anywhere; a private key only when the person asks to see it.

```swift
let npub = try keyPair.publicKey.npub     // npub1…
let nsec = try keyPair.privateKey.nsec    // nsec1… — never log this
```

## Storing Keys

``SecureKeyStore`` keeps key pairs in the Keychain under names you choose, called identities.

```swift
let keyStore = SecureKeyStore()

try await keyStore.store(keyPair, for: "main", name: "Personal")

// The public key can be read without unlocking anything
let publicKey = try await keyStore.publicKey(for: "main")

// The key pair itself
let stored = try await keyStore.retrieve(identity: "main")

// Everything the store holds: names and dates, no keys
for identity in try await keyStore.listIdentities() {
    print("\(identity.name), last used \(identity.lastUsedAt)")
}

try await keyStore.delete(identity: "main")
```

A store sees only the identities of its own Keychain service. Give two stores different services (`SecureKeyStore(service:)`) to keep their identities apart.

### Permissions

What an identity may be used for is stored with it.

```swift
// Sign, decrypt and derive; no biometrics
try await keyStore.store(keyPair, for: "everyday", permissions: .full)

// Sign only, and only after Face ID or Touch ID
try await keyStore.store(keyPair, for: "careful", permissions: .signOnly)

// Your own combination, here one that ends in a week
let aWeek = SecureKeyStore.KeyPermissions(
    canSign: true,
    canDecrypt: true,
    canDerive: false,
    requiresBiometrics: true,
    expiresAt: Date().addingTimeInterval(7 * 24 * 60 * 60)
)
try await keyStore.store(keyPair, for: "borrowed", permissions: aWeek)
```

A key stored with `requiresBiometrics` is a Keychain item the system itself will not release without the person's face or finger, and it stops being readable when the enrolled biometrics change. Ask first whether the device can do it:

```swift
let permissions: SecureKeyStore.KeyPermissions =
    await keyStore.isBiometricAuthenticationAvailable() ? .signOnly : .full
```

`retrieve(identity:authenticationRequired:)` asks for authentication even for a key that was stored without it, which suits a moment such as showing the `nsec`.

### Signing and Decrypting with a Stored Identity

The managers take an identity's name, and fetch the key for the one operation:

```swift
let content = ContentManager(relayPool: pool, eventCache: cache, keyStore: keyStore)
try await content.publishArticle(
    title: "Hello",
    content: "Written with a key from the Keychain.",
    using: "main"
)
```

Anything that takes a ``NostrSigner`` takes a `KeyPairSigner` made from a stored key, or a ``RemoteSignerManager``:

```swift
let local: any NostrSigner = KeyPairSigner(try await keyStore.retrieve(identity: "main"))
let remote: any NostrSigner = signerManager

try await content.react(to: eventId, with: "+", signer: local)
```

## More Than One Identity

Identities are independent of each other. ``SecureKeyStore/deriveIdentity(from:path:name:)`` makes a further one out of an existing one, so that one backup of the parent brings the children back:

```swift
let workIdentity = try await keyStore.deriveIdentity(from: "main", path: "work", name: "Work")
let workKey = try await keyStore.retrieve(identity: workIdentity)
```

The derivation is NostrKit's own, not BIP-32: other software cannot repeat it. For accounts that other wallets and signers can derive too, use the recovery phrase:

```swift
let first = try NIP06.deriveKeyPair(from: phrase, account: 0)
let second = try NIP06.deriveKeyPair(from: phrase, account: 1)
```

## Backups

A backup holds every identity of the store. The private keys in it are encrypted with AES-256-GCM under a key made from the password (PBKDF2, 600,000 rounds); names, dates and permissions are not secret and are stored as they are.

```swift
let backup = try await keyStore.createBackup(password: password)
try backup.write(to: backupURL, options: [.atomic, .completeFileProtection])

// On another device, or after a reinstall
let restored = try await keyStore.restoreBackup(
    from: try Data(contentsOf: backupURL),
    password: password
)
print("\(restored) identities restored")
```

`restoreBackup` leaves identities that already exist alone unless you pass `overwrite: true`. A wrong password throws ``SecureKeyStore/KeyStoreError/authenticationFailed``; a file that is not a backup, or was damaged, ``SecureKeyStore/KeyStoreError/backupCorrupted``.

## The Secure Enclave and iCloud Keychain

``EnhancedSecureKeyStore`` is a second store with more say over where a key is kept:

```swift
let enhanced = EnhancedSecureKeyStore()

// Encrypted under a key that cannot leave this device's Secure Enclave
let enclaveKey = try await enhanced.generateKeyPair(identity: "main", storageMethod: .secureEnclave)

// Synced to the person's other devices by iCloud Keychain
let syncedKey = try await enhanced.generateKeyPair(identity: "everywhere", storageMethod: .iCloudKeychain)

// A key for one purpose, a limited number of times
let limited = EnhancedSecureKeyStore.EnhancedPermissions(
    canSign: true,
    canDecrypt: false,
    usageLimit: 100
)
try await enhanced.store(keyPair, identity: "campaign", permissions: limited)
let signingKey = try await enhanced.retrieve(identity: "campaign", purpose: .signing)
```

The enclave cannot hold a Nostr key itself: it stores P-256 keys, and Nostr's are secp256k1. What it holds is the key that encrypts yours. A key that syncs through iCloud cannot be tied to biometrics by the system.

## Rules Worth Keeping

- Prefer a remote signer. The safest key is the one your app never sees.
- Hold a `KeyPair` for as long as an operation takes, not in a property.
- Never write a private key, an `nsec` or a recovery phrase to a log, to `UserDefaults`, to a file, or to the pasteboard without the person asking for it.
- A recovery phrase is the key. Show it once, on request, and do not store it.
- Deleting an identity cannot be undone. Offer a backup first.

## See Also

- <doc:GettingStartedWithRemoteSigning>
- ``SecureKeyStore``
- ``EnhancedSecureKeyStore``
- ``RemoteSignerManager``
