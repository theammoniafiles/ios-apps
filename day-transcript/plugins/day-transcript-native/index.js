// The Day Transcript web app talks to the native side through
// window.Capacitor.registerPlugin('DayTranscript') directly, so this
// package needs no JS surface of its own. This file exists only so the
// package is a valid npm module that Capacitor's iOS tooling can
// discover (via the "capacitor" key in package.json) and link as a pod.
module.exports = {};
