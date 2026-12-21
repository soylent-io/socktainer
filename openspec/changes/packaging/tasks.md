## 1. socktainer

- [ ] 1.1 Pin the container fork release the tap ships (apple container session)
- [x] 1.2 `fork-release.yaml`: test and build on both architectures, universal zip, SHA-256, installer (K2, K5)
- [x] 1.3 README: Intel/fork install, Homebrew service, release assets

## 2. Tap

- [ ] 2.1 `Formula/container.rb` for the container fork (apple container session, or reviewed by it)
- [ ] 2.2 `Formula/socktainer.rb`: source build at the fork tag, service block (K1, K3, K4); draft in `tap-draft/Formula/socktainer.rb`
- [ ] 2.3 Tap README rows; tap CI

## 3. Record

- [ ] 3.1 Manual `fork-release` run, then the first `v*-multiarch.*` tag: both runners green, draft release assets, installer on an Intel Mac
- [ ] 3.2 Intel Mac: `brew install`, `brew services start socktainer`, `docker context use socktainer`, conformance run
