# ft_lgtm
This document is a subject on observability, Kubernetes, and distributed systems.

## Architecture

![Architecture diagram: the Browser UI posts source and language to the Backend API, which answers 202 Accepted with a run ID and enqueues the job on a bounded job queue; a worker pool picks up the job, compiles the source to WASM, and runs it in a fresh WASI context; on success the source and output bundle are published to an IPFS node, which returns a CID and serves it to the IPFS network and gateways; the browser polls or subscribes with the run ID to get the status, output, errors, and CID](misc/architecture.svg)
