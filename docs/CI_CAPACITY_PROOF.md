# Archived Incus capacity experiment

On October 30, 2026, the Shipyard runner lab tested how Incus accounted for concurrent VM creation, interrupted operations and held storage. Its final run created one outer VM and issued 36 inner creation requests. The independent verifier confirmed the bounded capacity and cleanup results. The precise copy callback timing at daemon death remained unproven. [Original procedure, measurements and verification records](https://github.com/hwhh/shipyard/blob/4227c76b86c44c6fb56d435f3b566b6b59920e8f/docs/CI_CAPACITY_PROOF.md#completed-bounded-native-run-full-20261030t052855z)

The production queue admits work based on the host's available CPU, memory and storage and its outstanding reservations. Its scheduler and worker lifecycle tests run in Shipyard CI. [Production runner setup](SELF_HOSTED_RUNNERS.md)
