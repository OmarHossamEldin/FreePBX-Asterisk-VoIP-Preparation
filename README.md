# FreePBX + Asterisk VoIP Preparation Reading file.

## 1. Onboarding to Domain

**SIP (Session Initiation Protocol)** — the "control plane" protocol for VoIP. Think of it like HTTP for calls: it's a text-based protocol (looks like HTTP headers) used to negotiate "I want to call this address" — INVITE, RINGING, OK, BYE. It sets up a call but carries none of the actual audio.

**RTP (Real-time Transport Protocol)** — the "data plane." Once SIP negotiates a call, the actual audio/video packets flow over RTP, UDP-based, one stream per direction per call. This is why VoIP needs a wide range of UDP ports open (10100–10200 here) — each concurrent call needs its own port pair, unlike HTTP where everything multiplexes over 443.

**Codec** — how audio is encoded onto the wire (like a serialization format for audio). Opus is a modern, high-quality, low-bitrate codec — this repo compiles it in specifically because WebRTC and WhatsApp calling require it (older Asterisk installs only ship G.711/G.729).

**Asterisk** — the actual telephony engine/server. It's the "runtime" — it handles SIP signaling, RTP media, IVR logic, voicemail, call routing. It's configured via plain text config files (`/etc/asterisk/*.conf`) and controlled via a CLI (`asterisk -rx "command"`), similar in spirit to how you'd `redis-cli` into Redis.

**FreePBX** — a PHP/Apache web app (a "control plane UI + config generator") that sits on top of Asterisk. You click around a web GUI (extensions, trunks, IVRs, queues) and FreePBX writes out the Asterisk `.conf` files and reloads it. Analogy: Asterisk is like raw nginx config; FreePBX is like a CMS that generates nginx config for you. This distinction matters a lot for contributing — bugs are either "Asterisk isn't doing the right thing at the SIP/RTP layer" or "FreePBX generated the wrong config / has a UI/module bug."

**PJSIP** — the modern SIP stack/channel driver inside Asterisk (replaced the older `chan_sip`). When you see "PJSIP trunk," "PJSIP TLS," that's what's being configured.

**Trunk vs Extension** — an extension is an internal endpoint (a phone/softphone/WebRTC client registers to it). A trunk is a connection to an external SIP provider (e.g., Meta's WhatsApp SIP endpoint, or a carrier) that lets calls in/out of the PBX.

- A SIP trunk is one type of trunk — specifically one that uses the SIP protocol to hand off calls to a carrier or ITSP (Internet Telephony Service Provider) instead of a physical PSTN line. Concretely, one SIP trunk can carry many simultaneous calls (limited by your provider's "channel" limit), whereas an old-school analog line only handled one call at a time.
- Typical flow:
    - Someone dials your business number from a regular phone.
    - The call hits your SIP trunk provider (e.g., Twilio, Telnyx, a local carrier STC, We, Vodafone).
    - The provider forwards it over SIP/RTP to your PBX.
    - Your PBX routes it to an extension, IVR, ring group, etc.
    - outbound is the reverse — your PBX sends the call out through the trunk to the provider, who connects it to the PSTN.

**WebRTC here** — browsers have no access to raw TCP/UDP sockets for security, so JavaScript can't speak plain SIP (register as phone). Instead, FreePBX wraps SIP inside WebSocket messages on ports 8088/8089, which browsers allow. Libraries like JsSIP handle the wrapping/unwrapping in JavaScript. RTP audio still flows directly over UDP (10100–10200), so only signaling goes through WebSocket. For production, use WSS (TLS-encrypted) on port 8089.

---

## 2. Understanding the Environment — The VoIP Ecosystem

### FreePBX ↔ Asterisk, in Practice

Section 1 explained the two roles in theory. Here's what actually happens, end to end, when you click "Save" in the FreePBX GUI and then place a call:

```mermaid
flowchart TD
    A["Admin<br/>(Web Browser)"] -->|"clicks around GUI:<br/>extensions, trunks, IVRs"| B["FreePBX<br/>(PHP + Apache)<br/>Control Plane"]
    B -->|"writes / reloads"| C["Asterisk Config Files<br/>/etc/asterisk/*.conf"]
    C --> D["Asterisk Engine<br/>Runtime"]

    D --> E["SIP Signaling<br/>(PJSIP)"]
    D --> F["RTP Media<br/>(audio/video packets)"]
    D --> G["IVR / Voicemail /<br/>Call Routing Logic"]

    E & F --> H["Phones, Softphones,<br/>WebRTC Clients<br/>(Extensions)"]
    E & F --> I["External Providers<br/>e.g. WhatsApp, Carriers<br/>(Trunks)"]

    J["Autodialer Server<br/>(ARI client)"] -->|"REST calls<br/>(create channel, bridge, etc.)"| D
    D -->|"JSON Events<br/>ARI · WebSocket 8088/8089"| J

    style B fill:#4a90d9,color:#fff
    style D fill:#d94a4a,color:#fff
    style J fill:#c98a2e,color:#fff
```

**Reading it:**
- **You never talk to Asterisk directly.** FreePBX is the layer you click around in — it's a config generator, not the thing making calls.
- **FreePBX's only real job is writing files.** Every GUI action (new extension, new trunk, new IVR) ends with FreePBX rewriting Asterisk's `.conf` files and telling it to reload.
- **Asterisk is where calls actually happen.** Once configured, Asterisk handles SIP signaling and RTP media on its own — FreePBX isn't in the call path at all.
- **This is why bugs split into two buckets:** if a call won't connect or has no audio, that's an Asterisk/SIP/RTP problem. If a setting won't save or the GUI shows the wrong thing, that's a FreePBX problem.

### Talking to Asterisk From the Autodialer

**ARI — Asterisk RESTful Interface**
- ARI exposes Asterisk's raw building blocks directly — **channels, bridges, endpoints, media** — as REST resources, so you build your own call-control app instead of just triggering existing dialplan logic.
- REST calls in (HTTP), state changes out as **JSON events over a WebSocket** — using normal REST + JSON.
- This is the right tool when your app *is* the call logic (e.g. an autodialer deciding who to call, when, and what to do next), rather than just watching/nudging calls Asterisk is already handling.
- Runs over Asterisk's built-in HTTP server — same one used for WebRTC — configured in `ari.conf` / `http.conf`.
- **Postman collection:** [ARI collection](https://github.com/OmarHossamEldin/FreePBX-Asterisk-VoIP-Preparation/blob/master/Asterisk%20ARI%20API.postman_collection.json) *(internal — request access if you can't open it)*, or check the copy kept in the repo.

### Ports

* `80/443` – web GUI (HTTP/HTTPS), in case you are going to use it on a VPS or container
* `5060` – SIP protocol and softphone connections
* `8088/8089` – WebRTC WebSocket (WS/WSS) — also serves ARI (REST + WebSocket) for the autodialer
* `5061` – PJSIP TLS (WhatsApp). Not 50633 as in the original project: Windows can reserve ports above 49152
* `10100–10200/udp` – RTP media, published by Docker (a small range, because Docker is slow with very large ones)

### Docker Images

| Container | Image | Source |
| --- | --- | --- |
| `freepbx17-asterisk22-freepbx` (dashboard + Asterisk) | `freepbx:17-asterisk22-opus` | Built locally from `source/Dockerfile`, not pulled from Docker Hub |
| `freepbx17-asterisk22-db` (database) | `mariadb:10.11` | Docker Hub |

Versions in the FreePBX image, checked on 2026-12-22 (a rebuild or module update can change them): FreePBX 17 (`fwconsole` 17.0.35), Asterisk 22.12.0, PHP 8.2.37, Debian 12 (bookworm).

### Host Requirements

* Needs Docker with Docker Compose (Docker Desktop on Windows)
* Requires valid DNS in Docker's daemon config
* Fail2ban default: bans after 2 failed SIP attempts in 30 seconds, for 1 week

---

## 3. Getting Started

### Installation

**1. Create credential files** (MySQL root, FreePBX DB user, Postfix SMTP), then lock them down:

```bash
# MySQL root password
printf "yourStrongPassword" > mysql_root_password.txt

# FreePBX database user password
printf "yourStrongPassword" > freepbxuser_password.txt

# Postfix SMTP credentials (even if not using email notifications)
printf "[smtp.gmail.com]:587 your-email@gmail.com:yourAppPassword" > sasl_passwd.txt

# Secure the files
chmod 600 mysql_root_password.txt freepbxuser_password.txt sasl_passwd.txt
```

**2.** Optionally configure Postfix relay host

**3.** Create a file named `.env` with your PC/server network address (`ipconfig` on Windows). Phones send their audio to it:

```bash
EXTERNAL_IP=192.168.1.50
```

**4. Start it** (Docker Desktop on Windows, or Docker on Linux):

```bash
docker compose up -d
```

The first start builds the image (20-30 minutes) and then installs FreePBX, the modules, ARI and SSL by itself. Follow it with `docker compose logs -f freepbx` until it prints `FreePBX is ready`.

> **Note:** if you're on a company network, connect your VPN *before* the first start — corporate firewalls/proxies can block the Docker image build or package downloads.

| Task | Command |
| --- | --- |
| Start | `docker compose up -d` |
| Stop (keeps all data) | `docker compose down` |
| Status | `docker compose ps` |
| Delete everything, including data | `docker compose down -v` |

**After a PC restart** the containers start by themselves if they were running, once Docker is running (Docker Desktop starts when you sign in to Windows). After `docker compose down` they stay off until you run `docker compose up -d`.

**If your network address changes**, edit `.env` and run `docker compose up -d` again.

**5. Open the dashboard:**

  1. Go to `http://localhost/admin` (or `http://<server IP>/admin` from another device). HTTPS works too, but the browser may show a certificate warning.
  2. On the first visit you get the **Initial Setup** page. There is no default login: choose your own username, password and email. Do this straight away — until you do, anyone who can open the page can create the admin account.
  3. Log in with that account through **FreePBX Administration**.

**Connecting to Asterisk** — the first start enables ARI and creates a `dev` user (password: `docker compose exec freepbx cat /etc/asterisk/ari_additional_custom.conf`):
- ARI: `http://<host>:8088/ari` (HTTPS `8089`)
- CLI: `docker compose exec freepbx asterisk -rvvv`
- SIP traces: `sudo sngrep -d freepbxint` (or `-d any` to include trunk traffic)

**TLS/Certificates** — Needed for WebRTC and WhatsApp. Use FreePBX's Certificate Management to get Let's Encrypt (recommended) or upload a custom cert, then assign it under Asterisk SIP Settings and set the TLS Bind Port to 5061.

**WhatsApp Setup** — Needs a valid cert, a WhatsApp Business Account with API access, Meta business verification, and a PJSIP trunk pointed at Meta's SIP endpoint; port 5061 must be reachable from Meta's servers.

**WebRTC Setup** — Install a cert, confirm ports 8088/8089 are configured, enable WSS transports in PJSIP settings, then create WebRTC-enabled extensions and test via the User Control Panel (UCP).

**Storage** — All data lives in Docker volumes (`docker volume ls`), which survive `docker compose down`.


**6. Testing Your Setup with a Softphone (Linphone)** — Once an extension exists, the fastest way to confirm the whole stack (extension config → SIP registration → RTP audio) actually works end to end is to register a desktop/mobile softphone against it:

  1. **Create a PJSIP extension** — Applications > Extensions > Add Extension > "PJSIP Extension." Set an extension number (e.g. `1001`) and a secret (password), then Save and Apply Config.
  2. **Note the connection details** — server IP/hostname, extension number (SIP username), secret, and port (`5060` for plain SIP, or `5061` for TLS).
  3. **Install Linphone** — download the desktop or mobile build from [linphone.org/download](https://www.linphone.org/en/download/) for your OS.
  4. **Add the SIP account** — Linphone > Settings/Preferences > SIP Accounts > Add Account > "Use SIP Account." Username = extension number, Password = secret, Domain = server IP/hostname, Transport = UDP (5060) or TLS (5061).
  5. **Confirm registration** — a green/registered status next to the account name means the extension authenticated successfully against Asterisk.
  6. **Place a test call** — call between two extensions/devices, or dial Asterisk's built-in echo test (usually `*43`, if enabled) to confirm two-way RTP audio.
  7. **If it fails** — no registration means a blocked/unreachable port (5060 or 5061); registers but no audio means the RTP port range (10100–10200/udp) isn't open or `EXTERNAL_IP` in `.env` is wrong; TLS errors mean the cert isn't assigned under Asterisk SIP Settings.

## Resources
- [read me from original auther](./README-from--original-auther.md)
- [original repo](https://github.com/ekoyuliawan/freepbx-docker)
- [FreePBX Distro it's Asterisk + FreePBX + OS all in one](https://sangomakb.atlassian.net/wiki/spaces/FP/pages/713326867/FreePBX+Open+Source+-+Install+v17+with+ISO+Distro)
- [asterisk](https://docs.asterisk.org/)
