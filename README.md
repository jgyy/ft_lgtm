# ft_lgtm
This document is a subject on observability, Kubernetes, and distributed systems.

## Architecture

![Architecture diagram: the Browser UI posts source and language to the Backend API, which enqueues the job on a bounded job queue; a worker pool picks up the job, compiles the source to WASM, and runs it in a fresh WASI context; on success the source and output bundle are published to an IPFS node, which returns a CID and serves it to the IPFS network and gateways; the Backend API answers the same request with the status, output, errors, and CID](misc/architecture.svg)

## TODO

- [ ] Async execution (beyond the subject, after the mandatory part): the API returns a job id at once, a worker runs the job, and the client polls or streams the result.
