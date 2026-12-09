/* Meson hands valac --pkg for every pkg-config dependency, and libcacard
 * ships no vapi. The one function Proxima calls from it is declared where it
 * is used, in spice_console.vala (SmartcardRaw); this file only has to exist. */
