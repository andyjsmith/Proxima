/* The notes block and device strings. The expected notes were produced by
 * Proxima 1.x: the two builds share guests,
 * so they must write the block byte for byte alike. */

using Proxima;

void test_a_folder_is_appended_after_the_users_text () {
    var written = Notes.with_folder ("hello\n\nworld", { "Prod", "Café" });
    var expected = "hello\n\nworld\n\n=====BEGIN PROXIMA=====\n{\"folder\": [\"Prod\", \"Caf\\u00e9\"]}\n=====END PROXIMA=====";
    assert (written == expected);
    var folder = Notes.folder_of (written);
    assert (folder.length == 2 && folder[0] == "Prod" && folder[1] == "Café");
}

void test_settings_join_the_same_block_sorted () {
    var settings = Notes.default_settings ();
    settings.insert ("clipboard", "off");
    settings.insert ("protocol", "vnc");
    // "off" is not a stored spelling until it has been normalised.
    var normalised = Notes.normalise_settings (null);
    assert (normalised.lookup ("clipboard") == "enabled");
    settings.insert ("clipboard", "disabled");
    var written = Notes.with_settings (Notes.with_folder ("x", { "A" }), settings);
    var expected = "x\n\n=====BEGIN PROXIMA=====\n{\"folder\": [\"A\"], \"settings\": {\"clipboard\": \"disabled\", \"protocol\": \"vnc\"}}\n=====END PROXIMA=====";
    assert (written == expected);
    assert (Notes.settings_of (written).lookup ("protocol") == "vnc");
}

void test_clearing_the_last_value_removes_the_block_and_its_gap () {
    var notes = "a\n=====BEGIN PROXIMA=====\n{\"folder\": [\"A\"]}\n=====END PROXIMA=====\n\n\n\nb";
    assert (Notes.with_folder (notes, {}) == "a\n\nb");
}

void test_a_corrupt_block_is_left_alone () {
    var notes = "mine\n=====BEGIN PROXIMA=====\n{not json\n=====END PROXIMA=====";
    assert (Notes.folder_of (notes).length == 0);
    string remainder;
    Notes.parse (notes, out remainder);
    assert (remainder == "mine");
}

void test_unknown_device_fields_survive_an_edit () {
    var pairs = Devices.parse_pairs ("virtio=BC:24:11:0A:1B:2C,bridge=vmbr0,rate=10,queues=4");
    pairs = Devices.set_pair (pairs, "bridge", "vmbr1");
    pairs = Devices.set_pair (pairs, "tag", "100");
    assert (Devices.render_pairs (pairs) == "virtio=BC:24:11:0A:1B:2C,bridge=vmbr1,rate=10,queues=4,tag=100");
    string model, mac;
    Devices.nic_model (pairs, out model, out mac);
    assert (model == "virtio" && mac == "BC:24:11:0A:1B:2C");
    assert (Devices.render_pairs (Devices.parse_pairs ("qxl,memory=32")) == "qxl,memory=32");
}

void test_nic_slots_sort_numerically () {
    var config = JsonValue.new_object ();
    config.set ("net10", JsonValue.from_string (""));
    config.set ("net2", JsonValue.from_string (""));
    config.set ("network", JsonValue.from_string (""));
    var slots = Devices.nic_slots (config);
    assert (slots.length == 2 && slots[0] == "net2" && slots[1] == "net10");
    assert (Devices.free_nic_slot (config) == "net0");
    assert (Devices.valid_mac (Devices.random_mac ()));
}

int main (string[] args) {
    Test.init (ref args);
    Test.add_func ("/notes/folder-appended", test_a_folder_is_appended_after_the_users_text);
    Test.add_func ("/notes/settings-sorted", test_settings_join_the_same_block_sorted);
    Test.add_func ("/notes/block-removed", test_clearing_the_last_value_removes_the_block_and_its_gap);
    Test.add_func ("/notes/corrupt-block", test_a_corrupt_block_is_left_alone);
    Test.add_func ("/devices/unknown-fields-survive", test_unknown_device_fields_survive_an_edit);
    Test.add_func ("/devices/nic-slots", test_nic_slots_sort_numerically);
    return Test.run ();
}
