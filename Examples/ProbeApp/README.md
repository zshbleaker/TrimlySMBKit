# ProbeApp

Runs the measurements of `smbprobe bench` on an Apple TV, iPhone or iPad, over
the network the device is really on.

It is also an example of another project using the package: it depends on it by
the local path `../..`, and Xcode embeds `TrimlySMBKit.framework` and
`libsmb2.framework` in the app. The measurements themselves are
`Sources/SMBProbeCore`, which the project compiles along with its own three
files.

## From a Mac

```sh
DEVELOPMENT_TEAM=ABCDE12345 SMB_HOST=nas.local SMB_USER=me \
    Tools/bench-device.sh --device "Living Room" "Movies/clip.mov"
```

The script asks for the password, builds, installs, runs and prints the table.
See the top of the script for its options.

## By hand

Open `ProbeApp.xcodeproj`, choose your team under Signing, and run. Type the
server and the file into the form, or set them as environment variables of the
scheme: `SMB_HOST`, `SMB_PORT`, `SMB_USER`, `SMB_PASSWORD`, `SMB_DOMAIN`,
`SMB_FILE`, `SMB_SCENARIOS`, `SMB_SECONDS`, `SMB_BITRATE`, `SMB_ENCRYPT` (1) and
`SMB_VERBOSE` (1, the library's log on standard error). With `SMB_FILE` set the
app starts by itself. It stores nothing.

Before it measures, the app prints whether the device is on Wi-Fi or a cable.
For each finished scenario it prints one line of JSON, which `smbprobe report`
puts together, and `PROBE DONE` after the last.
