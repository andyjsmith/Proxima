/* DPAPI for secrets.vala.
 *
 * CryptProtectData encrypts against the logged-in Windows account, so the
 * blob is useless to another user or on another machine, and it needs no key
 * management. Written in C because Vala would need a binding for two calls.
 *
 * Elsewhere both functions report failure and secrets.vala falls back to
 * obfuscation, saying so.
 */

#include <glib.h>

#ifdef G_OS_WIN32
#include <windows.h>
#include <wincrypt.h>

static GBytes *
dpapi (gboolean protect, const guint8 *data, gsize length)
{
    DATA_BLOB in = { (DWORD) length, (BYTE *) data };
    DATA_BLOB out = { 0, NULL };
    BOOL ok;

    if (protect)
        ok = CryptProtectData (&in, L"proxima", NULL, NULL, NULL, 0, &out);
    else
        ok = CryptUnprotectData (&in, NULL, NULL, NULL, NULL, 0, &out);
    if (!ok)
        return NULL;

    GBytes *result = g_bytes_new (out.pbData, out.cbData);
    LocalFree (out.pbData);
    return result;
}

gboolean
proxima_secrets_platform_available (void)
{
    return TRUE;
}

GBytes *
proxima_secrets_platform_protect (const guint8 *data, gsize length)
{
    return dpapi (TRUE, data, length);
}

GBytes *
proxima_secrets_platform_unprotect (const guint8 *data, gsize length)
{
    return dpapi (FALSE, data, length);
}

#else

gboolean
proxima_secrets_platform_available (void)
{
    return FALSE;
}

GBytes *
proxima_secrets_platform_protect (const guint8 *data, gsize length)
{
    return NULL;
}

GBytes *
proxima_secrets_platform_unprotect (const guint8 *data, gsize length)
{
    return NULL;
}

#endif
