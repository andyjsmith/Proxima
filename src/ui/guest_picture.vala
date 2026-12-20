/* A framebuffer somebody else owns, kept as textures GTK can draw.
 *
 * A texture never changes once made, so a changed picture is a new texture.
 * Kept in squares, a change costs a copy of the squares it touches rather
 * than of the whole screen, and GTK repaints only those.
 *
 * When the picture is scaled, each square holds a little of its neighbours
 * and is drawn over them: squares that only met would show a line wherever
 * the join fell inside a pixel. At its own size they just meet, since what
 * overlaps has to be painted twice. */

namespace Proxima {

public class GuestPicture : Object {
    /* Pixel layouts, numbered as SPICE numbers them. */
    public const int FORMAT_555 = 16;
    public const int FORMAT_565 = 80;
    public const int FORMAT_XRGB = 32;

    private const int TILE = 256;
    private const int OVERLAP = 2;

    public int width { get; private set; }
    public int height { get; private set; }

    private uint8* source = null;
    private int format;
    private int stride;
    private int origin_x;
    private int origin_y;
    private Gdk.Texture?[] tiles = {};
    private bool[] stale = {};
    private int columns;
    private int rows;
    private int overlap;

    /* Show part of a framebuffer. The memory stays the caller's, who calls
     * damaged() when it changes and clear_source() before it goes. */
    public void set_source (uint8* data, int format, int stride, int x, int y, int width, int height) {
        source = data;
        this.format = format;
        this.stride = stride;
        origin_x = x;
        origin_y = y;
        if (width != this.width || height != this.height) {
            this.width = width;
            this.height = height;
            columns = (width + TILE - 1) / TILE;
            rows = (height + TILE - 1) / TILE;
            tiles = new Gdk.Texture?[columns * rows];
            stale = new bool[columns * rows];
        }
        for (int i = 0; i < stale.length; i++) {
            stale[i] = true;
        }
    }

    public bool shows (uint8* data, int width, int height) {
        return source == data && this.width == width && this.height == height;
    }

    /* What was last read stays drawable. */
    public void clear_source () {
        source = null;
    }

    /* In the framebuffer's coordinates, which may cover more than is shown.
     * False when nothing shown was touched. */
    public bool damaged (int x, int y, int width, int height) {
        var left = int.max (x - origin_x, 0);
        var top = int.max (y - origin_y, 0);
        var right = int.min (x - origin_x + width, this.width);
        var bottom = int.min (y - origin_y + height, this.height);
        if (left >= right || top >= bottom) {
            return false;
        }
        // The squares next door may hold a copy of the edge.
        left = int.max (left - overlap, 0);
        top = int.max (top - overlap, 0);
        right = int.min (right + overlap, this.width);
        bottom = int.min (bottom + overlap, this.height);
        for (int row = top / TILE; row <= (bottom - 1) / TILE; row++) {
            for (int column = left / TILE; column <= (right - 1) / TILE; column++) {
                stale[row * columns + column] = true;
            }
        }
        return true;
    }

    /* Read what has changed. The framebuffer must hold still meanwhile.
     * `exact` is for drawing one guest pixel to one of the screen's. */
    public void refresh (bool exact) {
        if (source == null) {
            return;
        }
        if (overlap != (exact ? 0 : OVERLAP)) {
            overlap = exact ? 0 : OVERLAP;
            for (int i = 0; i < stale.length; i++) {
                stale[i] = true;
            }
        }
        for (int i = 0; i < tiles.length; i++) {
            if (stale[i]) {
                int x, y, w, h;
                place (i, out x, out y, out w, out h);
                tiles[i] = copy_out (x, y, w, h);
                stale[i] = false;
            }
        }
    }

    /* As of the last refresh(), filling a rectangle. */
    public void draw (Gtk.Snapshot snapshot, double x, double y, double width, double height) {
        if (this.width <= 0 || this.height <= 0) {
            return;
        }
        var across = width / this.width;
        var down = height / this.height;
        // Plain linear filtering skips pixels when shrinking.
        var filter = overlap == 0 ? Gsk.ScalingFilter.NEAREST
                           : (across < 1 ? Gsk.ScalingFilter.TRILINEAR : Gsk.ScalingFilter.LINEAR);
        for (int i = 0; i < tiles.length; i++) {
            if (tiles[i] == null) {
                continue;
            }
            int left, top, w, h;
            place (i, out left, out top, out w, out h);
            var bounds = Graphene.Rect ();
            bounds.init ((float) (x + left * across), (float) (y + top * down), (float) (w * across),
                         (float) (h * down));
            snapshot.append_scaled_texture (tiles[i], filter, bounds);
        }
    }

    /* The picture in one piece, for a preview or a screenshot. */
    public Gdk.Texture? whole () {
        refresh (overlap == 0);
        if (width <= 0 || height <= 0) {
            return null;
        }
        var row = (size_t) width * 4;
        var pixels = new uint8[row * height];
        for (int i = 0; i < tiles.length; i++) {
            if (tiles[i] != null) {
                int x, y, w, h;
                place (i, out x, out y, out w, out h);
                download (tiles[i], (uint8*) pixels + y * row + (size_t) x * 4, row);
            }
        }
        return new Gdk.MemoryTexture (width, height, Gdk.MemoryFormat.B8G8R8X8, new Bytes.take ((owned) pixels), row);
    }

    /* What a square covers, overlap and all. */
    private void place (int index, out int x, out int y, out int w, out int h) {
        x = int.max (index % columns * TILE - overlap, 0);
        y = int.max (index / columns * TILE - overlap, 0);
        w = int.min ((index % columns + 1) * TILE + overlap, width) - x;
        h = int.min ((index / columns + 1) * TILE + overlap, height) - y;
    }

    private Gdk.Texture copy_out (int x, int y, int w, int h) {
        var row = (size_t) w * 4;
        var pixels = new uint8[row * h];
        for (int line = 0; line < h; line++) {
            uint8* from = source + (ssize_t) (origin_y + y + line) * stride;
            uint8* to = (uint8*) pixels + line * row;
            if (format == FORMAT_555 || format == FORMAT_565) {
                expand_row ((uint16*) from + origin_x + x, (uint32*) to, w);
            } else {
                Memory.copy (to, from + (size_t) (origin_x + x) * 4, row);
            }
        }
        return new Gdk.MemoryTexture (w, h, Gdk.MemoryFormat.B8G8R8X8, new Bytes.take ((owned) pixels), row);
    }

    private void expand_row (uint16* from, uint32* to, int count) {
        for (int i = 0; i < count; i++) {
            uint32 pixel = from[i];
            uint32 red, green;
            uint32 blue = pixel & 0x1f;
            if (format == FORMAT_565) {
                red = (pixel >> 11) & 0x1f;
                green = (pixel >> 5) & 0x3f;
                green = (green << 2) | (green >> 4);
            } else {
                red = (pixel >> 10) & 0x1f;
                green = (pixel >> 5) & 0x1f;
                green = (green << 3) | (green >> 2);
            }
            to[i] = (((red << 3) | (red >> 2)) << 16) | (green << 8) | (blue << 3) | (blue >> 2);
        }
    }

    // Bound for a place inside a buffer, where Vala's own wants an array.
    [CCode (cname = "gdk_texture_download")]
    private static extern void download (Gdk.Texture texture, uint8* to, size_t stride);
}

}
