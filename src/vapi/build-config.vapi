// Values the build hands the code, from meson.build.
[CCode (cprefix = "", lower_case_cprefix = "")]
namespace BuildConfig {
    [CCode (cname = "PROXIMA_VERSION")]
    public const string VERSION;
}
