# rsiFreeUp

Swift command-line proof of concept for reclaiming macOS purgeable storage by asking Apple's CacheDelete subsystem, without filling the disk with temporary files.

**Experimental v0.1.0.** The API is private and undocumented. No guarantee of compatibility, reclamation, or safety. Keep a current backup. macOS, not this tool, chooses which eligible files to discard.

## Build and run

On a Mac with Xcode or the Command Line Tools installed, in this directory:

```sh
/usr/bin/xcrun swiftc -swift-version 5 -O rsiFreeUp.swift -o rsiFreeUp
./rsiFreeUp --self-test
./rsiFreeUp
./rsiFreeUp --reclaim
```

The default command is read-only. `--reclaim` first displays the same inspection, then asks you to type `RECLAIM`. No root privileges, dependencies, helper installation, SIP changes, or Full Disk Access requests. Do not use `sudo`. 
`--help` and `--version` are also available. 


## Scope and safeguards

- Startup Data volume (`/System/Volumes/Data`) only. Uses fresh itemized estimates at urgency 3.
- Only `com.apple.fspurgeable_data` is eligible for a purge. The read-only query must return the requested volume and exactly that service, with a positive byte estimate and no error. The purge function is not resolved until after these checks and confirmation.
- A single targeted request uses the volume capacity as the requested amount, following Spare. This is a request for reclamation, not a storage allocation or a hard limit on bytes reclaimed.
- No direct file deletion, pressure files, cache-folder traversal, snapshot deletion, cloud eviction, system-asset purges or urgency-4 escalation. Photos, Spotlight, container caches and other services are not explicitly targeted. Again, the private API's internal behavior cannot be guaranteed; a successful query filter is a precaution, not proof of purge isolation.
- Private calls run in a supervised child process. The purge callback is retained, its response is synchronized, the run loop is serviced, and waits are bounded. A crash or timeout does not establish that a submitted purge was cancelled; do not retry blindly. No automatic retries.
- Foundation free-space readings before and after, the daemon's reported reclaimed bytes, and the fresh remaining service estimate are shown separately. The net change includes unrelated filesystem activity; the estimates may lag.

This intentionally implements only the common, well-supported purgeable-file path from both upstream projects. Spare also offers MobileAsset cleanup at urgency 1, and both projects describe an urgency-4 fallback for filesystem files. Those are omitted in this tool for a narrower proof of concept. Not all purgeable storage is appropriate to reclaim proactively.

## Verify on a Mac

Use the native `diskutil` command before and after the one confirmed reclaim operation:

```sh
diskutil info /System/Volumes/Data | /usr/bin/grep 'Container Free Space'
./rsiFreeUp --reclaim
diskutil info /System/Volumes/Data | /usr/bin/grep 'Container Free Space'
```

### Verified results

Successfully built and tested on December 4, 2026 on a MacBookPro18,3 (Apple silicon, arm64), running macOS 27.2.1 (build 26B131), using Swift 6.4. 

A single confirmed reclaim request targeted `com.apple.fspurgeable_data` at urgency 3 on `/System/Volumes/Data`.

| Measurement | Result |
|---|---:|
| Initial total purgeable estimate | 13,510,430,847 bytes |
| Initial target estimate | 5,634,793,472 bytes |
| CacheDelete-reported reclamation | 5,080,174,592 bytes |
| Foundation free-space increase | 5,080,076,288 bytes |
| APFS container free space before (diskutil) | 169,408,790,528 bytes |
| APFS container free space after (diskutil) | 174,488,604,672 bytes |
| APFS container free-space increase (diskutil) | 5,079,814,144 bytes |
| Remaining target estimate | 556,490,752 bytes |
| Total test sequence duration | ~15 seconds |

Approximately **5.08 GB of actual APFS container free space** was reclaimed. The independently measured increase was within 360,448 bytes of the amount reported by CacheDelete. The utility itself did not create pressure files, directly delete files, use elevated privileges, retry or escalate urgency. 

## Credits / references

The underlying reverse engineering is **MacSpace's**, and the minimal private API call pattern and service-filter check are adapted from **Spare**.  Both projects are MIT-licensed; their notices are preserved in LICENSE.

- [MacSpace — source repository](https://github.com/1architect/macspace-releases)
- [MacSpace — CacheDelete research and measured results](https://github.com/1architect/macspace-releases/blob/main/Docs/Research.md#cachedelete)
- [MacSpace — implementation layout (Platform client and CLI)](https://github.com/1architect/macspace-releases/blob/main/Docs/Handoff.md#repository-layout)
- [Spare — source repository](https://github.com/lumen-xx/spare)
- [Spare — CacheDelete.swift](https://github.com/lumen-xx/spare/blob/main/Sources/SpareCore/CacheDelete.swift)

License: MIT. Not affiliated with Apple or either upstream project.
