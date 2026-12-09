/* The termproxy client -- the cases that
 * need no widget. */

using Proxima;

TermProxyClient start_client (FakeStream stream, Mailbox? data = null, Mailbox? closed = null,
                              int cols = 80, int rows = 24) {
    var client = new TermProxyClient (stream, "root@pam", "PVEVNC:ticket", cols, rows);
    if (data != null) {
        client.data_received.connect ((bytes) => {
            data.put (Wire.text (bytes.get_data ()));
        });
    }
    if (closed != null) {
        client.closed.connect ((reason) => closed.put (reason));
    }
    client.start ();
    return client;
}

bool wait_authenticated (TermProxyClient client) {
    var deadline = get_monotonic_time () + 4 * TimeSpan.SECOND;
    while (!client.authenticated && get_monotonic_time () < deadline) {
        Thread.usleep (2000);
    }
    return client.authenticated;
}

void test_the_ticket_is_offered_as_its_own_line () {
    // The websocket handshake authorises the API call, not the console.
    var stream = new FakeStream ("OK".data);
    var data = new Mailbox ();
    var client = start_client (stream, data);
    stream.feed_text ("hello");
    assert (data.get () == "hello");
    var written = Wire.text (stream.written ());
    assert (written.has_prefix ("root@pam:PVEVNC:ticket\n"));
    client.stop ();
    client.join ();
}

void test_output_in_the_same_read_as_the_ok_is_not_lost () {
    var stream = new FakeStream ("OKhello".data);
    var data = new Mailbox ();
    var client = start_client (stream, data);
    assert (data.get () == "hello");
    client.stop ();
    client.join ();
}

void test_a_refused_ticket_is_reported_rather_than_hung_on () {
    var stream = new FakeStream ("NOPE".data);
    var closed = new Mailbox ();
    var client = start_client (stream, null, closed);
    var reason = closed.get ();
    assert (reason != null && "refused the ticket" in reason);
    client.join ();
}

void test_keystrokes_are_framed_with_a_byte_length () {
    var stream = new FakeStream ("OK".data);
    var client = start_client (stream);
    assert (wait_authenticated (client));

    client.send_text ("ls\r");
    assert (stream.wait_written ("0:3:ls\r".data));
    // A length in bytes, not characters: the server reads that many bytes
    // off the socket and would lose sync on anything non-ASCII otherwise.
    client.send_text ("é");
    assert (stream.wait_written ({ '0', ':', '2', ':', 0xc3, 0xa9 }));
    client.stop ();
    client.join ();
}

void test_the_initial_size_is_sent_after_authenticating () {
    var stream = new FakeStream ("OK".data);
    var client = start_client (stream, null, null, 100, 30);
    assert (stream.wait_written ("1:100:30:".data));
    client.stop ();
    client.join ();
}

void test_a_resize_is_sent_once_and_only_when_it_changes () {
    var stream = new FakeStream ("OK".data);
    var client = start_client (stream, null, null, 80, 24);
    assert (wait_authenticated (client));
    assert (client.send_resize (120, 40));
    assert (stream.wait_written ("1:120:40:".data));
    assert (!client.send_resize (120, 40));
    client.stop ();
    client.join ();
}

void test_the_far_side_closing_is_reported_as_a_closure_not_a_fault () {
    var stream = new FakeStream ("OK".data);
    var closed = new Mailbox ();
    var client = start_client (stream, null, closed);
    assert (wait_authenticated (client));
    stream.hang_up ();
    var reason = closed.get ();
    assert (reason != null && "closed" in reason.down ());
    client.join ();
}

void test_an_error_before_authentication_is_named () {
    var stream = new FakeStream ();
    stream.hang_up ();
    var closed = new Mailbox ();
    var client = start_client (stream, null, closed);
    var reason = closed.get ();
    assert (reason != null && "authenticat" in reason.down ());
    client.join ();
}

void test_stopping_ends_the_keepalive_at_once () {
    // The keepalive sleeps 30 seconds between pings; a stop must not wait
    // that out.
    var stream = new FakeStream ("OK".data);
    var client = start_client (stream);
    assert (wait_authenticated (client));
    var before = get_monotonic_time ();
    client.stop ();
    client.join ();
    assert (get_monotonic_time () - before < 2 * TimeSpan.SECOND);
}

void test_friendly_reason_does_not_show_a_winerror () {
    var reset = new IOError.CONNECTION_CLOSED ("An existing connection was forcibly closed (10054)");
    assert ("connection to the console" in TermProxy.friendly_reason (reset));
    var expired = new StreamError.PROTOCOL ("the ticket expired");
    assert (TermProxy.friendly_reason (expired) == "the ticket expired");
}

int main (string[] args) {
    Test.init (ref args);
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);
    Test.add_func ("/termproxy/ticket-is-its-own-line", test_the_ticket_is_offered_as_its_own_line);
    Test.add_func ("/termproxy/output-with-the-ok-is-kept", test_output_in_the_same_read_as_the_ok_is_not_lost);
    Test.add_func ("/termproxy/refused-ticket", test_a_refused_ticket_is_reported_rather_than_hung_on);
    Test.add_func ("/termproxy/keystrokes-framed-by-bytes", test_keystrokes_are_framed_with_a_byte_length);
    Test.add_func ("/termproxy/initial-size", test_the_initial_size_is_sent_after_authenticating);
    Test.add_func ("/termproxy/resize-once", test_a_resize_is_sent_once_and_only_when_it_changes);
    Test.add_func ("/termproxy/far-side-closing", test_the_far_side_closing_is_reported_as_a_closure_not_a_fault);
    Test.add_func ("/termproxy/error-before-auth", test_an_error_before_authentication_is_named);
    Test.add_func ("/termproxy/stop-ends-keepalive", test_stopping_ends_the_keepalive_at_once);
    Test.add_func ("/termproxy/friendly-reason", test_friendly_reason_does_not_show_a_winerror);
    return Test.run ();
}
