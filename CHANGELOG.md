# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.3.8] - 2026-12-16

### Changed

- The plugin image bundles Tailscale v1.106.5 (was v1.106.4).

### Security

- The plugin is built with Go 1.27.5 (was 1.27.4), which fixes GO-2026-7037,
  GO-2026-7038, GO-2026-7039, GO-2026-7049, GO-2026-7051 and GO-2026-7052 in
  `net/http`, `encoding/json` and `mime/multipart`; tslink needs Go 1.27.5 or
  later.
- `golang.org/x/net` is updated to v0.65.0 for GO-2026-7051 and GO-2026-7052 in
  its `http2` and `idna` packages. tslink calls neither vulnerable function.

## [0.3.7] - 2026-12-14

### Changed

- The plugin image bundles Tailscale v1.106.4 (was v1.104.4), built with Go
  1.27.5; tslink needs Go 1.27.4 or later.
- tailscaled sees the container's interfaces in `/sys`, a read-only sysfs
  mounted in the container's network namespace: Tailscale 1.106 opens up to 16
  TUN queues, one per CPU, and counts them there.

### Fixed

- A container that serves only plain HTTP no longer gets a Let's Encrypt
  certificate, which counted against Let's Encrypt's limits: Tailscale 1.106
  fixes the bug that fetched one
  ([tailscale/tailscale#21693](https://github.com/tailscale/tailscale/issues/21693)).
  The warning for a container that serves on its own name now applies to HTTPS
  only.

### Added

- The serve option `backend=https`, for `http` and `https` rules, makes Tailscale
  connect to the container's port over TLS, without checking its certificate,
  so it can use HTTP/2 with the application, such as
  `tslink.serve.443=https:8443?backend=https`. Without it, Tailscale speaks
  HTTP/1.1 to the container, except for gRPC.

## [0.3.6] - 2026-10-29

### Changed

- The plugin image bundles Tailscale v1.104.4 (was v1.104.1), built with Go
  1.27.3, which it requires.

### Fixed

- A node no longer stops before control has fetched its drained Service list
  in cases where tslink did not wait before: a removal whose request timed out
  but took effect, a fetch control made before the drain, a removal by the
  certificate lease holder or by the start's pruning, and a tailscaled that
  restarted or crashed during the drain or before control fetched a removal.
  Leave waits for a fetch from the new tailscaled. A fetch of a removal no
  longer counts once the Service was advertised again, as by the re-advertising
  of a Service control had not fetched.
- A container that leaves while its node is still starting no longer stops a
  tailscaled that advertises Services: the start finishes, and the node is
  drained before it stops. This includes Services in the node's state that
  the container no longer names.
- A Service advertised once the node was drained, by a request carried out
  late, is drained again.

## [0.3.5] - 2026-10-19

### Added

- A container can be the backend of several Tailscale Services, with the
  labels `tslink.service.<name>.serve.<port>`; each Service is advertised once
  its own configuration and certificate are in place, and all are drained
  together on stop. `/ready` lists each Service's state under `services`.
  Upgrade every node before deploying these labels: older versions ignore
  them. `tslink.service` with `tslink.serve.<port>` works as before.
- `tslink version` prints the versions of tslink and its bundled Tailscale.

### Changed

- A Service whose serve configuration fails is retried in place, with a
  warning in the endpoint's status until it succeeds; before, tailscaled
  restarted, without draining what it advertised.
- At start, tslink removes Services in the node's state that the container's
  labels no longer name, and a drain clears every Service the node advertises.
  A node that had such Services removed, or could not have them removed, is
  drained when it stops, even if its container names no Service.
- A readiness endpoint (`tslink.health`) accepts at most 16 connections at a
  time, and closes a connection that has not sent its request headers within 2 s
  (was 5 s), so a flood of connections cannot hold it.
- `/ready` reports two more states before `ready`, so a healthcheck on it
  now waits until control routes traffic to the host: `awaiting-control`
  until control has fetched the node's Service list after tslink advertised
  a Service, and `ports-uncovered` when the host does not serve every port
  of the Service's definition, which control treats as partially configured
  and sends nothing to. The status file warns of both (`control/<service>`,
  `ports/<service>`). The ports come from the node's capabilities or, for an
  OAuth client with the `services:read` scope, from Tailscale's API. A
  latched endpoint stays ready and shows them under `services`.
- `tslink diag --preflight` checks more: E1 also flags a container that
  enables forwarding by sysctl or runs without seccomp or AppArmor
  confinement, and E2 a container that mounts the shared certificate
  directory (the plugin's `shared.source`). A deployment that passed before
  may now report "violated".
- With a shared certificate directory, stack tasks keep their certificates
  in `certs/by-stack/<stack>/`, with a copy of the shared ACME account key;
  other containers keep `certs/`. A stack takes over a valid certificate for
  its Service from `certs/` instead of getting a new one, but a Service
  moved to another stack, or a renamed stack, gets a new certificate, which
  counts against Let's Encrypt's limit of 5 for each name in a week.
- The documentation states that tslink is not tested with Tailnet Lock, and
  is expected to work under it only with a pre-signed auth key. It also
  describes failed DNS-01 validations of HTTPS certificates,
  Services that control does not fetch, and drains that control fetches
  after tslink's 10 s limit.

- The plugin creates its data directory, `/var/lib/docker-plugins/tailscale`,
  as it starts: it no longer needs to exist before the install, and a host
  without it no longer leaves the plugin disabled. For this, Docker mounts
  the host's `/var/lib` into the plugin, which unmounts it before it serves;
  `docker plugin upgrade --grant-all-permissions` grants the new mount. The
  default of `shared.source` is now `/var/lib`, which sets no shared
  directory: as with the old default, the data directory, certificates stay
  in the data directory's `certs/`.

### Removed

- The `tslink.loginserver` network option. The control server is now the
  plugin setting `TSLINK_LOGIN_SERVER`, for every network on the host: an
  `https` URL, or an `http` URL with an IP address, since tailscaled resolves
  names with the container's DNS servers and plain http does not
  authenticate the server. Any other value keeps the plugin from starting.
  Recreate networks that set the option without it, with the same auth key:
  with another key, their containers register as new nodes.

### Fixed

- With `TSLINK_LOG_LEVEL` at `warn` or `error`, the plugin still logged its
  start line at info, before the setting applied.
- A login that control answered after more than 60 s, as during a rollout
  of many tasks, restarted tailscaled, which then registered a second node:
  control named it `<hostname>-1`, and the first, offline node kept the
  name (#127). tslink now warns at 60 s and waits up to 4 more minutes for
  the registration in progress. A registration answered even later still
  leaves the orphaned first node; tslink now reports a node named
  `<hostname>-N` as a `node-name` warning in the status and the log.
- After a plugin restart, which drains each Service backend on shutdown and
  advertises it again on start, control sometimes never fetched the node's
  new Service list: the host stayed inactive, and a Service with no other
  host unreachable, until the next change. tslink now advertises a Service
  anew when control has not fetched it within 15 s, up to 3 times.
- The plugin binary, run with arguments it does not know, exits with usage
  instead of starting a plugin instance, which on the host could install
  isolation chains the host's settings turn off.
- Without arguments, the plugin binary starts a plugin instance only inside a
  Docker plugin, which it recognizes by the plugin socket directory Docker
  mounts. On a host or in a container, it exits with usage (#96).
- Builds from a source tree without Git metadata, such as the cluster test
  bed's, reported `tslink (devel)`. The builds now stamp the version
  (`scripts/version.sh`) into the binary, and the plugin logs it at start.
- With a shared certificate directory (`shared.source`), a stack that named
  another stack's Service took its certificate lease, which control never
  let it use, and the other stack's replicas waited for the lease: its
  certificate was neither issued nor renewed while the first stack ran.
  Each stack now keeps its certificates and leases in a directory of its
  own.

### Security

- A network that names a control server of its own is refused: creating one
  with the `tslink.loginserver` option fails, whatever its credential. On one
  that an earlier version created, a container fails to start with an error
  naming `TSLINK_LOGIN_SERVER`, and one already running when the plugin
  restarts gets the status `failed`, naming it. A network could
  otherwise have nodes present their credential, one minted from the cluster
  credential included, to a server it chose
  ([GHSA-28r2-gm83-4qwq](https://github.com/matchory/tslink/security/advisories/GHSA-28r2-gm83-4qwq);
  affects v0.2.0 to v0.3.4).

## [0.3.4] - 2026-10-17

### Fixed

- A start without the saved list of Docker's bridges, as the first after an
  upgrade from v0.3.2 or earlier, keeps the bridges the host's tailnet
  isolation already covers. Before, it covered only Docker's default
  interface names until Docker listed its bridges, so containers on a bridge
  with its own name could reach the host's tailnet for that time.
- The list of Docker's bridges is synced to disk when saved, so it survives
  a host crash, and saved again at the next listing if saving it failed.
- While Docker cannot list its bridges at start, the plugin no longer
  reapplies its isolation and warns every second: it warns once, and
  applies the list once Docker answers. With `TSLINK_ISOLATE_HOST_TAILNET`
  off, it does not list them at all.

## [0.3.3] - 2026-10-17

### Fixed

- With `TSLINK_ISOLATE_HOST_TAILNET` on, the plugin no longer comes up
  disabled after a host reboot. It listed Docker's bridge networks before
  opening its socket, and Docker, which answers no API call involving
  plugins until the socket is open, gave up waiting and disabled it. The
  plugin now starts with the bridges Docker listed last, saved in the data
  directory as `bridges`, and lists them once Docker answers.

## [0.3.2] - 2026-10-14

### Changed

- tailscaled forwards DNS queries to the servers of `dns` in
  `/etc/docker/daemon.json` when the container sets none of its own. Docker
  does not show them in the container's configuration: tslink reads them from
  the comments Docker writes in the container's `/etc/resolv.conf`. Before,
  tailscaled used the host's resolvers.
- The plugin image bundles Tailscale v1.104.1 (was v1.102.5).
- tslink configures serving, advertises and drains Tailscale Services over
  tailscaled's LocalAPI instead of running the `tailscale` CLI, and runs the
  CLI no more. A Service's endpoints are set in one change, which fails if
  another client changed the serve config meanwhile. A backend that must not
  be advertised yet, as the replica issuing the certificate, is no longer
  advertised for a moment and drained again. Serve errors read differently:
  a node without tags fails with `service hosts must be tagged nodes`.
- The plugin warns at startup of certificates and keys left in the data
  directory's `certs/` once `shared.source` points elsewhere; it leaves
  them for the operator to remove.
- A Service backend waiting for control's approval is logged at the info
  level, and warned of only if control has not approved it after two
  minutes. Before, every start warned, before control had caught up.
- A start of tailscaled abandoned because the endpoint stopped, as when the
  plugin restarts while endpoints start, is logged at the info level, not
  as an error.

## [0.3.1] - 2026-10-14

### Changed

- `tslink diag --preflight` also reports an isolation chain that drops
  nothing, as after a flush that kept its jump, for E5; names a missing
  plugin for E8, as for E5 and E6; and no longer logs the plugin's warning
  about a relaxed `TSLINK_TAG_SCOPE`.
- The plugin logs from the info level on, set by the new plugin setting
  `TSLINK_LOG_LEVEL` (`debug`, `info`, `warn` or `error`). Before, it always
  logged at the debug level.
- The supervisor notices a crashed tailscaled as soon as it exits, and
  restarts it after its usual backoff. Before, it noticed the crash at its
  next health check, up to 5 seconds later.

### Fixed

- A `tslink.service` name with upper-case letters fails the container's
  start for good. Tailscale keeps the case it is given, so the name could
  differ from the one control approves the node for.
- A login that fails on stale state is retried as a new device. Before,
  tslink deleted the state files under the running tailscaled, which kept
  its keys and wrote them back, and retried with the same node key.
- Stopping an endpoint stops a login again in progress: before, a node that
  had lost its login could keep its supervisor's stop waiting 10 seconds
  and go on logging in after.
- The watchdog checks endpoints a minute after the plugin starts, and every
  minute after; the first check came two minutes in.
- A new auth key whose old state could not be wiped fails the container's
  start, which is retried, rather than recording the new key over the old
  node's identity. An ephemeral node whose supervisor does not stop within
  its 10 seconds keeps its state for garbage collection, rather than having
  it deleted under a tailscaled that may still run.
- A `tslink.service` label that is not a valid Service name, `svc:`
  followed by a DNS label, fails the container's start for good, as an
  invalid hostname does. Before, tailscaled refused it on every retry, and
  a name shorter than `svc:` made the readiness endpoint drop each request.

## [0.3.0] - 2026-10-13

### Changed

- tslink checks option and label keys against the ones it knows.
  `docker network create` fails for a network option under `tslink.` that
  tslink does not know, such as a misspelt `tslink.authkye`, which left the
  network with the cluster or plugin credential, and for an MTU that is not
  a number from 576 to 65535, which tslink replaced with 1500. An endpoint
  option under `tslink.` fails the endpoint: the undocumented endpoint option
  `tslink.hostname` is gone, use the label. A container label under
  `tslink.` that tslink does not know is logged as a warning. Tests check
  the reference pages against the keys tslink reads.
- A kill event costs no Docker inspect: the stop signal and endpoints of a
  container on a tslink network come from its connect event or recovery,
  and kills of other containers are ignored. Before, every kill on the host
  cost one inspect.
- `tslink.serve.<port>` endpoints are configured in the order of their
  ports, rather than in an order that changed from one start to the next.
- A `tslink.serve.<port>` label whose port is not a port number, or whose
  protocol is unknown, is ignored with a warning; an unknown protocol was
  logged only at debug level, and a label like `tslink.serve.https` kept the
  container's Tailscale Service from being advertised. Serve warnings name
  the container.

### Fixed

- A container removed right after its stop signal, as by `docker rm -f`, had
  its Service backends drained only when it left the network: the inspect
  that read its networks failed. They now drain on the stop signal.
- A container that recovery adopted, as after a plugin restart or upgrade,
  got no IPAM address on its veth if Join had not added it (versions before
  0.2.3): recovery now reads it from Docker.
- Starting Tailscale for a container with `tslink.service` and no
  `tslink.serve.<port>` label fails before it takes a state directory.

## [0.2.4] - 2026-10-13

### Changed

- A watchdog run that finds the iptables rules in place starts 6 iptables
  processes instead of 66: it lists each table once with `iptables-save` and
  checks a chain's rules one by one only when its listing changed. Setting up
  a container starts 6 instead of 12, and the host endpoints a container's
  tailscaled advertises are read without starting any, instead of 3 each
  time.
- The conntrack entries of newly mapped containers are deleted with one pass
  through the conntrack table per batch, after the port mappings are written,
  instead of one pass per container with the mapping lock held.

### Fixed

- An OAuth client secret with `?ephemeral=1` (or `TRUE`, or an empty value)
  registered ephemeral nodes, but tslink treated them as persistent and never
  logged them out when their containers left. tslink now reads the attribute as
  Tailscale does, and `docker network create` refuses a secret with an empty or
  invalid `ephemeral` or `preauthorized` value.
- tailscaled was killed with SIGKILL whenever its container left or the plugin
  stopped. It now gets SIGTERM and up to 5 s to shut down cleanly.
- The last lines tailscaled wrote before it exited could be missing from
  `tailscaled.log`, often the ones that say why it exited.
- After many failed restarts of tailscaled in a row, the supervisor restarted
  it without pausing.
- A container that left while its node was starting could keep its readiness
  endpoint (`tslink.health`) listening, and its network namespace alive.
- After a firewall reload or `iptables -F` removed them, tslink's forwarding
  rules and MASQUERADE of its veth range came back only when a container
  joined after a plugin restart, and containers' tailscaled lost its
  connections until then. The watchdog now restores them every minute.
- Stopping any container on the host made the plugin inspect it twice, and a
  Docker API call that did not return stalled the plugin's handling of every
  Docker event after it. A stopping container is now inspected once, and each
  call of the event handling gives up after 10 s.
- The watchdog inspected the network of every network attachment of every
  container on the host each minute. It now lists the networks once per scan.
- Plugin shutdown stopped containers' tailscaled one after another, up to 5 s
  each, and ran out of time on a host with several containers. It now stops
  them in parallel within its deadline, and a start still in progress ends
  with the plugin instead of retrying until its container was stopped.
- Draining a Service backend on the container's stop signal waited for its
  serve configuration to finish, up to 30 s per serve endpoint. The drain now
  cancels the configuration.
- Stopping a node waited for serve, advertise and drain commands in progress
  to time out, up to 30 s.
- A node logged in again after control deleted it started a second
  certificate watcher for its Service.
- Two containers whose endpoint IDs share their first 8 characters get the
  same veth name, and the second container's join deleted the first
  container's veth, cutting it off. The second join now fails with an error
  naming the collision; only a leftover veth without an address is replaced.
- A veth pair that could not be brought up stayed behind on the host.
- An address the kernel refused on the container's veth was ignored, and the
  container joined without it. The join now fails with the error.
- A thread that could not switch back from a container's network namespace
  went back to the plugin's thread pool, where other work then ran in that
  container's namespace. Such a thread now ends.
- A container's network namespace path that is a link with a relative target
  failed to resolve.

### Security

- Repairing the isolation chains (G1, G2), after a firewall reload or another
  program changed them, emptied each chain and added its rules back one by
  one, and moved the jump to it by deleting and inserting it: for those
  moments, containers reached the host's tailnet addresses and each other's
  veth addresses. Each repair is now a single `iptables-restore` transaction.

## [0.2.3] - 2026-10-13

### Fixed

- A container could not reach its own name: Docker lists the address it
  assigns on a tslink network in the container's `/etc/hosts`, but tslink
  never configured it. tslink now puts it on the container's veth as a /32.
  A process that resolves its own name, such as RabbitMQ's epmd, could not
  reach itself.

### Security

- `tslink diag --preflight` also checks the other containers of a stack that
  uses a tslink network for privileges and protected mounts (E1, E2): the
  stack's author chose them too, and a privileged one gets root on the host.
- G5 (OAuth client secrets do not leak) is guarded by tests instead of a
  manual check.

## [0.2.2] - 2026-10-12

### Added

- `TSLINK_HOST_ENDPOINTS` plugin setting: the host's private addresses
  containers' tailscaled advertise alongside their external port, so nodes on
  hosts that share a network connect directly instead of over DERP (default
  `auto`).

### Fixed

- Nodes on different hosts that share a private network fell back to DERP
  when the network in front of the hosts drops UDP to the containers' ports:
  containers' tailscaled now also advertise the host's private addresses. A
  peer's probe that reached a container's port before the container sent
  anything blocked the container's own packets to that peer; the host now
  drops such probes.

## [0.2.1] - 2026-10-10

### Added

- `TSLINK_WIREGUARD_PORTS` plugin setting: the host ports that containers'
  tailscaled leave the host on, one for each container (default
  `61000-65535`).

### Fixed

- Traffic between nodes on different hosts went over DERP instead of a direct
  connection. Every container's tailscaled uses UDP port 41641, and the
  host's masquerading changed that port only towards destinations another
  flow from the host already used it for, such as the STUN servers. A
  container then advertised a port that peers' packets did not reach. Each
  container now leaves the host on a port of its own, for every destination.
- A container that left while its Tailscale was starting kept that start
  running: tailscaled started after the container was gone, its login ran
  until it timed out a minute later, and an ephemeral node's state directory
  stayed behind without its `ephemeral` mark, so garbage collection never
  removed it. Leaving now aborts the start and its login, and once the start
  has returned, an ephemeral node it may have registered is logged out and
  its state removed. The state directory stays claimed until then. A start
  the plugin's shutdown interrupts keeps its node and state for recovery.
- A container whose Tailscale Service backend was drained outside tslink, as
  by `tailscale serve drain` from the `tslink-drain` systemd unit, waited the
  full 10 seconds for control when it left. tslink drained it again, which
  changed nothing control would fetch. A Service the node no longer advertises
  now counts as drained, and the container leaves without waiting.
- The plugin logged `Watchdog recovery failed: ... context canceled` as an
  error when it stopped during a watchdog scan. A scan cut short by the
  shutdown is no longer an error.

### Security

- Built with Go 1.27.2 and golang.org/x/net v0.60.0, which fix
  vulnerabilities in `net/http` and its HTTP/2 implementation (GO-2026-6612,
  GO-2026-6613, GO-2026-6617). Building tslink requires Go 1.27.2 or later.

## [0.2.0] - 2026-10-09

The first release of this fork. Changes since upstream
[aaomidi/tslink](https://github.com/aaomidi/tslink) v0.1.0. The Swarm
features were tested on three- and five-node swarms; see
[docs/testing.md](docs/testing.md).

### Added

- `tslink.health=<port>` container label: tslink serves `GET /ready` on that
  port of the container's loopback, `200` once the node is up, its serve
  configuration applied and, for a Tailscale Service, the node advertised and
  approved by control as a backend; `503` with the state otherwise. It lets a
  Docker healthcheck gate start-first updates on the Service having its new
  backend. Once ready, a task stays ready until it is drained or leaves, so a
  plugin restart does not make Swarm replace it.
- Docker Swarm support. The driver has global scope, so the options of a
  network created on a manager reach every node. A network created by
  `docker stack deploy` serves only that stack's tasks, and stack tasks keep
  their state under `by-stack/<stack>/<hostname>`.
- `tslink.tags` network option. It overrides the `tslink.tags` container
  label, so containers cannot choose their own tags.
- Tailscale OAuth client secrets as `tslink.authkey`. Their nodes are
  ephemeral unless `?ephemeral=false` is appended; ephemeral nodes are logged
  out, with retries, and their state deleted when the container leaves.
- Self-healing: a failed Tailscale start is retried with backoff until the
  container leaves, unless the error is permanent (wrong stack, invalid
  hostname). The supervisor resumes after a crash-loop cooldown, and logs a
  node in again with `--force-reauth` when its device was deleted or expired.
- Recovery after a plugin restart reapplies routes and records the veth of
  running containers, and brings up nodes that are still logged in without
  the auth key, so a revoked or rotated secret does not take them down.
- Garbage collection after recovery and after every watchdog scan removes
  ephemeral state, sockets and status files that no endpoint uses. It logs
  orphaned ephemeral nodes out first, so their devices disappear at once and
  a fixed `tslink.hostname` keeps its name after a crash.
- Draining: Tailscale Service backends are drained when Docker sends a
  container its stop signal and when the plugin shuts down, and advertised
  again on start.
- `deploy/systemd`: a `docker.service` drop-in and `tslink-drain` script that
  drain every backend on the node before dockerd stops, for restarts and
  reboots.
- Status files: each endpoint's state (`running`, `retrying` with the error,
  or `failed`) in `/var/lib/docker-plugins/tailscale/status/<endpoint>.json`.
  `tslink diag` and `scripts/tslink-diag.sh` list containers whose Tailscale
  is not running, and why.
- The plugin image ships a pinned Tailscale, updated by Dependabot.
- `com.docker.network.driver.mtu` sets the MTU of tslink's interface.
- `tslink.loginserver` network option: a custom control server, such as
  headscale.
- `tslink.serve` options: `?proxy-protocol=1|2` on `tcp` and
  `tls-terminated-tcp` endpoints sends the caller's address in a PROXY
  protocol header; `?accept-app-caps=<cap>[,<cap>]` on `http` and `https`
  endpoints forwards the caller's app capabilities in the
  `Tailscale-App-Capabilities` header.
- tailscaled writes to its own `tailscaled.log` per endpoint, rotated at
  10 MB, instead of the plugin log; `plugin.log` is rotated at 50 MB.
- Documentation: [node provisioning](docs/guides/provision-a-node.md),
  [credentials and tags on Swarm](docs/reference/credentials.md), the Swarm test
  reports, `SECURITY.md` and `CONTRIBUTING.md`.
- `test/cluster`: scripts that build a Swarm test bed and a regression suite.
- `test/integration`: an end-to-end test against a local headscale, run in CI
  on every pull request.
- Cluster credential: networks without `tslink.authkey` register their nodes
  with an OAuth client secret in `oauth-client.secret` in the plugin's data
  directory, so stack files carry only their tags. The file is read at every
  registration, so replacing it rotates the secret. A stack using it may only
  use `tag:<stack>` and `tag:<stack>-*`.
- `tslink.ephemeral=true|false` network option: whether the network's nodes
  are ephemeral, for keys that do not say so, such as auth keys and
  headscale's keys. With `true`, nodes are logged out and their state deleted
  when the container stops. It is appended to an OAuth client secret without
  an `ephemeral` parameter; a contradicting parameter, an invalid value, or
  `false` with the cluster credential fails network creation.
- Shared HTTPS certificates: tailscaled keeps its certificates in the new
  `shared` mount, which can point at a volume shared between hosts. Replicas of
  a Tailscale Service share its certificate: one replica issues it while the
  others wait, and they are advertised once it exists.

- Garbage collection cleans the shared certificate directory: certificates
  (and keys) of names that expired more than 7 days ago, keys without a
  certificate and temporary files, tslink's and tailscaled's, older than a
  day, and certificate leases not refreshed for an hour. The ACME account key
  and unknown files are kept.
- Warnings about shared HTTPS certificates: a renewal the ACME server refused
  because another replica's renewal order is pending (`alreadyReplaced`), and
  a certificate with less than 14 days left. The plugin log warns once an
  hour, or once a day for the expiry, per name; the endpoint's status file
  lists them under the new `warnings` field until a certificate is issued, and
  so does `tslink diag`.
- A `dns-upstreams` warning in the endpoint's status and `tslink diag` when
  tailscaled falls back to resolvers neither the container nor the host
  lists; a later start with resolvers of either clears it.
- Panics and goroutine dumps name the endpoint of each goroutine that runs
  its Tailscale: they carry the label `endpoint` with the first 12
  characters of the endpoint ID.
- SECURITY.md describes tslink's security model: the guarantees it makes and
  the environment properties they rely on. A test fails if a published
  guarantee has no test that verifies it.
- `tslink diag --preflight` checks, on the host it runs on, the environment
  properties the security model relies on: privileges and mounts of
  containers on tslink networks, Swarm tasks outside stacks, the host's
  tailnet isolation (its setting and iptables chains), how the plugin was
  installed, the shared certificate directory and Tailnet Lock on every
  node. Run it on every node of a Swarm.
- `tslink diag --preflight` checks that tslink's isolation is in force (its
  jumps lead the mangle table's FORWARD and INPUT chains) and reports a
  widened `TSLINK_TAG_SCOPE`.
- SECURITY.md publishes two more guarantees: containers do not reach each
  other through tslink's veths (G2), and a stack's nodes get only what its
  own network grants (G4).

### Changed

- Documentation restructured into a tutorial, task guides, a reference and
  explanations under `docs/` (index in [docs/README.md](docs/README.md)),
  written to a style guide based on ASD-STE100 ([docs/STYLE.md](docs/STYLE.md)).
  The readme is now a short landing page. `docs/credentials.md` and
  `docs/node-provisioning.md` point to the new pages.
- tslink reads tailscaled's status, preferences and serve config through
  its LocalAPI instead of the `tailscale` CLI, with a client of the bundled
  Tailscale's version. `tslink diag` no longer needs a `tailscale` binary.
- tslink logs nodes in and out and takes them down through tailscaled's
  LocalAPI, as `tailscale up` would, instead of running the CLI. The auth
  key goes to tailscaled only over its socket, and the plugin itself
  exchanges an OAuth client secret for a single-use key with the node's
  tags, through Tailscale's API.
- Building tslink requires Go 1.27.1 or later.
- CI reports golangci-lint and govulncheck findings to GitHub code scanning,
  and test results and per-package coverage in each run's summary.
- The Go module path is `github.com/matchory/tslink`.
- Images are published as `ghcr.io/matchory/tslink:<version>-<arch>`. The
  documentation installs the plugin under the alias `tslink`, so networks and
  stack files name the driver `tslink:latest` whatever the version and
  architecture.
- The plugin recognises its networks by ID, not by the driver name, so it
  works under any alias.
- Routing: containers keep Docker's gateway, so Docker's DNS server resolves
  public names for containers on a tslink network alone. Only tailscaled's
  own traffic, marked `0x80000`, routes through tslink's veth.
- A state directory serves one endpoint at a time; a second container with
  the same hostname on a node waits without an identity.
- Container names that are not valid hostnames are converted to valid
  hostnames; an invalid `tslink.hostname` label is refused.
- `tslink.direct` defaults to `false` for containers with `tslink.service`, so
  Service replicas no longer each serve on, and fetch a certificate for, a
  name of their own. tslink warns when a container serves HTTP on its own
  name ([tailscale/tailscale#21693](https://github.com/tailscale/tailscale/issues/21693)).
- CI moved to GitHub Actions with golangci-lint, super-linter and CodeQL;
  dependency updates come from Dependabot instead of Renovate.
- Network creation fails when `tslink.authkey` or `TS_AUTHKEY` is a key other
  than an OAuth client secret with parameters (`?...`) appended: `tailscale
  up` would pass them to control as part of the key, which is then invalid.

### Removed

- Downloading Tailscale at runtime: tslink runs only the bundled binaries.
  `TS_VERSION` other than `bundled` and `TS_PATH` are ignored with a warning.

### Fixed

- Two containers on one host could get the same veth subnet, with even
  odds at about 150 tslink containers per host, and 1% at about 18. The host
  then sent the second container's Tailscale traffic to the first, and the
  second stayed offline. A container now gets the first subnet, from the one
  its endpoint ID names, that no host interface uses.
- After a plugin restart, nodes that were still logged in could stay offline
  for good against a control server not on port 443, such as headscale on
  port 8080: `tailscale up` restarted their control client right after
  tailscaled had dialled control, and tailscaled then dials port 443 only,
  retry after retry. Such nodes now get their settings with `tailscale set`,
  and `tailscale up` runs only when their tags or control server changed.
- On hosts with systemd-resolved, tailscaled fell back to the plugin's
  `resolv.conf` after any change of the host's DNS, so Tailscale's resolver
  stopped forwarding to the container's other DNS servers: systemd-resolved
  replaces the file the plugin's `resolv.conf` is a bind mount of, and the
  kernel refuses to mount over a replaced file. tailscaled's mount namespace
  now drops that mount first.
- Stopping tailscaled waited for its process in two goroutines at once,
  which `os/exec` does not allow: a data race.
- tailscaled froze when it wrote a line longer than 64 KiB: the plugin
  stopped reading its output, and tailscaled blocked on the full pipe.
- After a reboot the plugin failed to start, because it mounted
  `/var/run/docker/netns` before Docker had created it, and dockerd then kept
  restarting.
- Devices were orphaned when Docker detached a container's other networks
  before tslink logged it out.
- Recovered endpoints leaked their veth and NAT rules when they stopped.
- Two containers with the same `tslink.hostname` on one node shared a node
  key.
- After a plugin restart, networks without running containers were
  forgotten, and new containers on them failed with "network not found".
- A Service whose configuration arrived after Tailscale was up was never
  advertised again, so a backend drained in its state stayed drained.
- HTTPS serving never got a certificate on hosts whose resolver is on the
  host's loopback, such as systemd-resolved: tailscaled used the host's
  `resolv.conf` inside the container's network namespace. It now uses the
  host's upstream resolvers as Docker picks them for containers:
  systemd-resolved's upstreams instead of `127.0.0.53`. Not Docker's embedded
  resolver, which forwards to tailscaled in a container with
  `dns: [100.100.100.100]`, and tailscaled forwarded back to it, so public
  names did not resolve.
- A container with `dns: [100.100.100.100, 10.0.0.53]` never reached
  `10.0.0.53`: Docker asks the first server and accepts its "not found", and
  tailscaled forwarded to the host's resolvers. tailscaled now forwards to
  the container's own DNS servers other than Tailscale's and Docker's, as
  Docker's embedded resolver does, and to the host's only without any.
- The first replica of a Tailscale Service with HTTPS waited up to an hour for
  its certificate, since tailscaled only fetches it right away if control has
  already announced the Service's name.
- A hostname's state directory kept its `ephemeral` marker when a
  persistent network used it after an ephemeral one, so garbage collection
  could log the persistent node out and delete its state. The marker now
  follows the network that uses the directory.
- Callers of a Tailscale Service failed for minutes when a backend left right
  after it was drained: its node was logged out before control had processed
  the drain. Leaving now waits for control to fetch the drained Service list,
  at least one and at most ten seconds, before it logs the node out or stops
  its tailscaled.
- A Service backend whose task crashed or completed got no stop signal and
  was never drained. Leaving drains it.
- Leaving or deleting an endpoint held the driver's lock while it logged the
  node out, and blocked every other network call on the node meanwhile.
- A replica drained while it waited for its Service's certificate was
  advertised again once the certificate appeared, or when its tailscaled
  restarted. The replica issuing the certificate was advertised before the
  certificate existed; it now waits for it.
- Such a replica, never advertised, waited ten seconds when it left and
  warned that control did not fetch its drain: there was nothing to fetch.
- Every container leaving logged `Failed to kill tailscaled: os: process
  already finished`: tailscaled exits by itself once it is down.

- A container whose endpoint recovery failed, for example because its
  routing could not be restored, could not start Tailscale on its next
  endpoint: its state directory stayed claimed and the start retried forever.
- A container that joined while the Docker event stream was down never
  started Tailscale. The watcher now asks for missed events when it
  reconnects, and the watchdog starts joined endpoints that never got a start.
- Recovery no longer crashes on containers whose network settings Docker
  leaves out.
- A connect event or watchdog start that arrived while a container was
  leaving could start its tailscaled again, which then ran until Docker
  deleted the endpoint. Once a container begins to leave, nothing starts it.
- Errors from `tailscale serve`, `advertise`, `drain` and `logout` include
  the CLI's output again, and the hints for untagged Service hosts and
  pending approval appear: tslink dropped the output of every completed
  line.

### Security

- OpenTelemetry, which the Docker client pulls in, is at v1.42.0, with fixes
  for GO-2026-5506, whose vulnerable code tslink called, and GO-2026-5158.
- The host's tailnet isolation now covers bridges with their own names
  too. It matched Docker's default interface names only, so a container on
  a bridge network whose bridge a stack file named
  (`com.docker.network.bridge.name`), or on a default bridge renamed in
  `daemon.json`, reached the tailnet through the host's tailscaled and the
  host's own tailnet address. tslink takes the names from Docker, at start,
  on every watchdog run and when a bridge network is created.
- A container on a bridge network whose bridge has its own name
  (`com.docker.network.bridge.name`, which a stack file may set) reached
  any port of a tslink container's veth address: the veth isolation matched
  Docker's interface names only. It now drops everything forwarded to
  tslink's veths that answers no connection the container opened, except
  WireGuard from a colocated node's tailscaled, whatever interface it
  arrives on. That also stops a LAN host that routes `10.200.0.0/16`
  through the Docker host.
- tailscaled no longer stores Taildrop files. They went to its state
  directory on the host, where no container sees them: a peer the control
  server lets send files, or an untagged node's own container, could fill the
  host's disk. A read-only mount in tailscaled's own mount namespace now
  refuses them, files received before are deleted when tailscaled starts, and
  tailscaled does not start if the mount fails.
- Containers no longer reach each other through tslink's veths. The host
  forwards between the veths' subnets, so a container reached any tslink
  container's veth address, on any network, past Docker's network isolation
  and the tailnet's ACLs: with an ordinary socket through its Docker gateway,
  or with raw frames through its veth. Only tailscaled's WireGuard port passes
  between them now, so colocated nodes keep their direct connection rather
  than falling back to DERP; tailscaled listens on the fixed port 41641 for
  this. The rules are always on and stay when the plugin stops.
- A stack using the cluster credential is now confined to the exact tag
  `tag:<stack>`, not `tag:<stack>-*`. The prefix form let a stack claim a
  longer-named stack's base tag: stack `a` could register `tag:a-b`, stack
  `a-b`'s identity. The plugin setting `TSLINK_TAG_SCOPE=prefix` restores the
  old behaviour for operators who need it.
- Containers no longer reach the tailnet through the host's own tailscaled.
  On a host running tailscaled, any container reached the tailnet with the
  host's identity: one on Docker's bridges with an ordinary socket, and one on
  tslink with raw frames (`CAP_NET_RAW`, granted by default) past the
  unreachable routes in its namespace, through its veth or `docker_gwbridge`.
  tslink now drops traffic from container interfaces to `tailscale*` and to the
  host's tailnet addresses, in the host's mangle table, where containers cannot
  change it. DNS to `100.100.100.100` stays allowed. This applies to all
  containers on the host; `TSLINK_ISOLATE_HOST_TAILNET=false` turns it off.
- The certificate domain, built from the `tslink.service` label and the
  control server's MagicDNS suffix, is checked to be a DNS name before it
  names files in the certificate directory. A label or suffix with `..` or a
  slash could otherwise make the plugin create and delete lease files outside
  that directory, as root.
- tailscaled no longer inherits the plugin's `TS_AUTHKEY`. tailscaled does
  not use it, and its peerapi serves its environment to peers that the
  control server grants debug access.
- Tailnet ranges are unreachable in the container's main routing table, so
  tailnet traffic leaves through the container's own tailscaled or not at
  all, never through the host's Tailscale.
- The auth key is passed to `tailscale up` on stdin instead of its command
  line, where it was visible in the host's process list.
- tailscaled no longer reaches the host's D-Bus system bus, which the plugin
  sees in the host's `/run`. When tailscaled fell back to the plugin's
  `resolv.conf` (see Fixed), it configured the host's systemd-resolved, as
  root, with the control server's DNS settings, for the host link with the
  index its `tailscale0` has in the container: often the host's primary
  interface. tailscaled does not start if the bus cannot be hidden.

[Unreleased]: https://github.com/matchory/tslink/compare/v0.3.8...HEAD
[0.3.8]: https://github.com/matchory/tslink/compare/v0.3.7...v0.3.8
[0.3.7]: https://github.com/matchory/tslink/compare/v0.3.6...v0.3.7
[0.3.6]: https://github.com/matchory/tslink/compare/v0.3.5...v0.3.6
[0.3.5]: https://github.com/matchory/tslink/compare/v0.3.4...v0.3.5
[0.3.4]: https://github.com/matchory/tslink/compare/v0.3.3...v0.3.4
[0.3.3]: https://github.com/matchory/tslink/compare/v0.3.2...v0.3.3
[0.3.2]: https://github.com/matchory/tslink/compare/v0.3.1...v0.3.2
[0.3.1]: https://github.com/matchory/tslink/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/matchory/tslink/compare/v0.2.4...v0.3.0
[0.2.4]: https://github.com/matchory/tslink/compare/v0.2.3...v0.2.4
[0.2.3]: https://github.com/matchory/tslink/compare/v0.2.2...v0.2.3
[0.2.2]: https://github.com/matchory/tslink/compare/v0.2.1...v0.2.2
[0.2.1]: https://github.com/matchory/tslink/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/matchory/tslink/compare/v0.1.0...v0.2.0
