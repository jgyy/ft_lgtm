# ft_lgtm
This document is a subject on observability, Kubernetes, and distributed systems.

## Architecture

![Architecture diagram: the Browser UI posts source and language to the Backend API, which enqueues the job on a bounded job queue; a worker pool picks up the job, compiles the source to WASM, and runs it in a fresh WASI context; on success the source and output bundle are published to an IPFS node, which returns a CID and serves it to the IPFS network and gateways; the Backend API answers the same request with the status, output, errors, and CID](misc/architecture.svg)

## IPFS

A [Kubo](https://github.com/ipfs/kubo) node runs in the cluster. After a successful run the backend uploads `main.go` and `output.txt` to it as one directory and returns the directory's CID. The directory is served at `http://ipfs.lgtm.local/ipfs/<cid>/`.

### Public gateways

The CID is announced to the IPFS network, so anyone can find which node holds it. Opening it through a public gateway such as `ipfs.io/ipfs/<cid>` also needs a connection to the node, and on the campus network that fails:

- The campus NAT gives one local port a different public port for each destination (symmetric NAT), so the node has no stable public address and hole punching cannot work.
- The router accepts no port-mapping requests (UPnP, NAT-PMP, PCP), and there is no IPv6.

Port 4001 (TCP and UDP) is already forwarded from the host through the VM to the node, so the node is reachable once inbound connections can get to the host. Options for the defence:

- A phone hotspot, if its NAT keeps one public port per local port (not tested yet).
- The whole VM on a remote server with a public IP.
- A WireGuard tunnel to a small server with a public IP (for example an AWS instance) that only forwards port 4001 to the node, while every project service stays in the local VM (not built yet).

## TODO

- [ ] Public IPFS access: test a phone hotspot; if that fails, add the WireGuard tunnel as an optional step, so `make` still works without it.
- [ ] Async execution (beyond the subject, after the mandatory part): the API returns a job id at once, a worker runs the job, and the client polls or streams the result.
