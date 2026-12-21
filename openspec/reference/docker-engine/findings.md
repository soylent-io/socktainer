  Through socktainer (`scripts/bench/density.sh -n 5`, Intel Mac 16 GiB, container
  1.7.1-multiarch.4): `docker run --rm alpine true` 2.5–2.6 s (16 s for the first run after the
  services restarted); `docker run -d` 2.1–2.6 s each; 294 MB host `footprint` per idle alpine
  container (117 MB used in the guest); web-db Compose stack `up --wait` 13.7 s with pulled
  images, 1.1 GB on the host for its two VMs [v: density.sh, 2026-12-14].