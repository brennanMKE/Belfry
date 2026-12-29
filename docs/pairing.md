# How Belfry pairing works, compared with SSH

Pairing lets an app on one computer (the client, such as Batty or the `belfry` command) open
terminals on another (the host). It does the job that keys in `authorized_keys` do for SSH: each side
proves that it holds a key the other side already knows. No password is stored or sent.

**A pairing doesn't cover the whole computer.** It connects one user account on the client to one user
account on the host.

## Pairing a device

1. On the host, open pairing: **Pair a Device** in Belfry.app, or `belfry pair` in a terminal. The
   window stays open for 2 minutes and takes one device.
2. On the client, choose the host in Batty, or run `belfry hosts pair <address>`.
3. The host shows a 4-digit PIN. Type it on the client.
4. Each side saves the fingerprint (SHA-256) of the other's public key. Pairing closes.

The PIN itself is never sent. Both sides use it in a key exchange (SPAKE2+, RFC 9383) that is tied to
the keys of that connection. Someone in between therefore gets one guess for each try and can't test
PINs offline. After 3 wrong tries the host shows a new PIN, and after 3 PINs the window closes: 9
guesses at most.

After that, every connection uses mutual TLS 1.3. Both sides present their key, and only the saved
fingerprints count. Certificates are self-signed, so host names, expiry dates and certificate
authorities play no part. A host can change its address and stay paired.

Outside the pairing window, a client with an unknown key is refused during the TLS handshake. While the
window is open, it can reach only the server's basic information and the pairing requests.

## What a pairing covers

**On the client: one user account.** All clients of the regular build share one key and one list of
hosts, so Batty and `belfry` pair once. Batty Beta and `belfry-beta` have their own key and list, and
pair separately. Another user account on the same Mac isn't paired.

**On the host: one Belfry server, which runs as one user.** Its terminals run as that user. There is no
user name to choose. Another account on the host needs its own Belfry server and its own pairing.
Belfry and Belfry Beta on the same host are two servers, and each is paired separately.

**In one direction.** Pairing with a host doesn't let that host connect back.

## Compared with SSH

| | SSH with keys | Belfry |
|---|---|---|
| Who may connect | `~/.ssh/authorized_keys` in each account | `paired-devices.json` in that user's Belfry data folder |
| How the client knows the host | `known_hosts`; the first connection often accepts the key unchecked | The host's key is saved during pairing, and the PIN confirms it |
| Adding a client | Copy its public key to the host, for example with `ssh-copy-id` | Type the PIN while pairing is open on the host |
| Server | Usually one for the machine; the user name picks the account | One for each user; the server you connect to is the account |
| Client key | Usually a file, often one for each user, optionally with a passphrase | One for each user and build, in the Secure Enclave when the Mac has one, otherwise a file only the user can read. No passphrase |
| Limits for one key | Options in `authorized_keys`, such as `command=` and `restrict` | Permissions for each device, see below |
| Removing a client | Delete its line; open sessions continue | Unpair it; its open streams close and its next connection is refused |
| Sessions | End with the connection, unless `tmux` or similar keeps them | The terminal keeps running on the host, and the client can come back to it |

Two similarities matter most: the private key never leaves the client, and whoever can use it can act as
that user on the host.

## Permissions for each device

A newly paired device can create terminals and control its own (`controlOwn`), watch terminals that
other devices created (`observeOthers`) and read the host's logs (`logs`). Controlling other devices'
terminals (`controlOthers`) is off until someone turns it on at the host.

```sh
belfry devices                                      # who is paired, and with which permissions
belfry devices permissions <pin> -logs              # take a permission away
belfry devices unpair <pin>                         # remove a device
```

Here `<pin>` is the start of the device's key fingerprint, as `belfry devices` shows it, not the 4-digit
PIN. Belfry.app shows the same list. On the client, `belfry hosts` lists the paired hosts, and
`belfry hosts remove <name>` forgets one; that alone doesn't unpair the client on the host.

## What to keep in mind

- **A paired device can run anything as the host's user,** as with an SSH key. Pair only devices you
  trust, and unpair one that is lost.
- **Programs of the same user on the client can probably use the pairing too.** The Secure Enclave
  keeps the key from being copied to another Mac, but no passphrase or Touch ID guards its use.
- **Programs of the same user on the host could change the list of paired devices,** as they could
  change `authorized_keys`. Belfry's commands for pairing and permissions ask for a person in a
  terminal and refuse processes from an agent terminal. That is a safeguard, not a barrier against a
  program that wants to get around it.
- **The browser UI doesn't use pairing.** It has its own sign-in, with Tailscale and passkeys.

## More detail

- [PIN pairing: the key exchange](design/pairing-pin.md)
- [Security review of pairing](security-review-pairing.md)
- [Pairing in the client API and on the wire](batty-integration.md#pairing)
- [The `belfry` command on a computer without a server](client-only.md)
