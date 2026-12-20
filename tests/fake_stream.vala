/* A ByteStream stand-in for the protocol tests: what the client wrote, and
 * what it will read. The test feeds the far side's bytes and hangs up when
 * the script is done. */

public class FakeStream : Object, Proxima.ByteStream {
    private Mutex mutex;
    private Cond changed;
    private ByteArray incoming = new ByteArray ();
    private ByteArray outgoing = new ByteArray ();
    private bool hung_up = false;
    public bool closed { get; private set; }

    public FakeStream (uint8[]? first = null) {
        if (first != null) {
            feed (first);
        }
    }

    // -- the far side ----------------------------------------------------

    public void feed (uint8[] data) {
        mutex.lock ();
        incoming.append (data);
        changed.broadcast ();
        mutex.unlock ();
    }

    public void feed_text (string text) {
        feed (text.data);
    }

    /* The way a test says "the far side hung up": reads drain what is left,
     * then see the end. */
    public void hang_up () {
        mutex.lock ();
        hung_up = true;
        changed.broadcast ();
        mutex.unlock ();
    }

    public uint8[] written () {
        mutex.lock ();
        var copy = outgoing.data.copy ();
        mutex.unlock ();
        return copy;
    }

    /* Whether the client has written `needle`, waiting up to `ms` for it. */
    public bool wait_written (uint8[] needle, int ms = 4000) {
        var deadline = get_monotonic_time () + ms * 1000;
        mutex.lock ();
        bool found;
        while (!(found = contains (outgoing.data, needle))) {
            if (!changed.wait_until (mutex, deadline)) {
                found = contains (outgoing.data, needle);
                break;
            }
        }
        mutex.unlock ();
        return found;
    }

    public static bool contains (uint8[] haystack, uint8[] needle) {
        if (needle.length == 0) {
            return true;
        }
        for (int i = 0; i + needle.length <= haystack.length; i++) {
            if (Memory.cmp (&haystack[i], needle, needle.length) == 0) {
                return true;
            }
        }
        return false;
    }

    // -- ByteStream ------------------------------------------------------

    private Bytes take (size_t count) {
        var chunk = new Bytes (incoming.data[0:count]);
        incoming.remove_range (0, (uint) count);
        return chunk;
    }

    public Bytes read (size_t count) throws Error {
        mutex.lock ();
        while (incoming.len < count && !hung_up && !closed) {
            changed.wait (mutex);
        }
        if (incoming.len < count) {
            mutex.unlock ();
            throw new Proxima.StreamError.CLOSED ("connection closed by peer");
        }
        var chunk = take (count);
        mutex.unlock ();
        return chunk;
    }

    public Bytes read_some (size_t limit = 65536) throws Error {
        mutex.lock ();
        while (incoming.len == 0 && !hung_up && !closed) {
            changed.wait (mutex);
        }
        var chunk = take (size_t.min (limit, incoming.len));
        mutex.unlock ();
        return chunk;
    }

    public void write (uint8[] data) throws Error {
        mutex.lock ();
        if (closed) {
            mutex.unlock ();
            throw new Proxima.StreamError.CLOSED ("stream is closed");
        }
        outgoing.append (data);
        changed.broadcast ();
        mutex.unlock ();
    }

    public void close () {
        mutex.lock ();
        closed = true;
        changed.broadcast ();
        mutex.unlock ();
    }
}

/* A string out of a thread, with a timeout: the signals the clients emit
 * come from their own threads. */
public class Mailbox : Object {
    private AsyncQueue<string> queue = new AsyncQueue<string> ();

    public void put (string value) {
        queue.push (value);
    }

    public new string? get (int ms = 4000) {
        return queue.timeout_pop ((uint64) ms * 1000);
    }
}

public uint8[] hex (string text) {
    var data = new uint8[text.length / 2];
    for (int i = 0; i < data.length; i++) {
        data[i] = (uint8) ((text[2 * i].xdigit_value () << 4) | text[2 * i + 1].xdigit_value ());
    }
    return data;
}
