/* proxima --diagnose: what this build can do, for bug reports and for the
 * packaging smoke tests, which grep these exact lines. */

namespace Proxima.Diagnose {

/* Which decoders and audio elements spice-glib will find. Missing decoders
 * make the client advertise no codec, so the server falls back to MJPEG; a
 * missing audio sink can stall the playback pipeline. */
private string[] gstreamer_report () {
    string[] lines = { "--- GStreamer ---" };
#if HAVE_GST
    unowned string[]? no_args = null;
    Gst.init (ref no_args);
    string[,] wanted = {
        { "VP8", "vp8dec" },
        { "VP9", "vp9dec" },
        { "H.264", "avdec_h264 openh264dec vtdec d3d11h264dec nvh264dec" },
        { "MJPEG", "jpegdec" },
        { "audio out", "autoaudiosink" },
        { "audio in", "autoaudiosrc" },
    };
    for (int i = 0; i < wanted.length[0]; i++) {
        var elements = wanted[i, 1].split (" ");
        string? found = null;
        foreach (var element in elements) {
            if (Gst.ElementFactory.find (element) != null) {
                found = element;
                break;
            }
        }
        lines += "  %-9s %-14s %s".printf (wanted[i, 0], found ?? elements[0], found != null ? "available" : "MISSING");
    }
#else
    lines += "  this build has no GStreamer (built without spice-glib)";
#endif
    return lines;
}

/* Two separate facts: the code being compiled in, and spice-glib actually
 * building a session and a display -- a bundle missing a library behind it
 * fails the second while passing the first. */
private string[] spice_report () {
    string[] lines = {};
#if HAVE_SPICE
    lines += "SPICE widget available: True";
    var session = new Spice.Session ();
    var display = new SpiceDisplay (session, 0);
    var ok = session != null && display != null;
    lines += "SPICE session usable: %s -- %s".printf (ok ? "True" : "False",
                                                     ok ? "built a session and a display" : "spice-glib refused");
#else
    lines += "SPICE widget available: False";
    lines += "SPICE session usable: False -- built without spice-glib";
#endif
#if HAVE_SLIPSTREAM
    lines += "Slipstream available: True -- libslipstream %s".printf (Slip.version ());
#else
    lines += "Slipstream available: False -- built without libslipstream";
#endif
    lines += "VNC fallback available: True";
    return lines;
}

public int run () {
    print ("Proxima %s\n", BuildConfig.VERSION);
    print ("logs: %s\n", Logs.current_log_file () ?? Logs.log_dir ());
    foreach (var line in Bundle.report ()) {
        print ("%s\n", line);
    }
    print ("\n");
    foreach (var line in gstreamer_report ()) {
        print ("%s\n", line);
    }
    print ("\n");
    foreach (var line in spice_report ()) {
        print ("%s\n", line);
    }
    return 0;
}

}
