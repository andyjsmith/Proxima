/* Just enough DES for VNC authentication.
 *
 * RFB's "VNC Authentication" encrypts a 16 byte server challenge with
 * DES-ECB, keyed by the password. Its one deviation from textbook DES is that
 * every key byte is bit-reversed first -- an accident of the original
 * implementation that every VNC server and client has reproduced since.
 *
 * Written out rather than taken from a crypto library: it is 16 bytes of
 * ECB, not a security boundary, and no library is worth adding for it.
 */

namespace Proxima.Des {

private const int[] IP = {
    58, 50, 42, 34, 26, 18, 10, 2, 60, 52, 44, 36, 28, 20, 12, 4,
    62, 54, 46, 38, 30, 22, 14, 6, 64, 56, 48, 40, 32, 24, 16, 8,
    57, 49, 41, 33, 25, 17, 9, 1, 59, 51, 43, 35, 27, 19, 11, 3,
    61, 53, 45, 37, 29, 21, 13, 5, 63, 55, 47, 39, 31, 23, 15, 7,
};

private const int[] FP = {
    40, 8, 48, 16, 56, 24, 64, 32, 39, 7, 47, 15, 55, 23, 63, 31,
    38, 6, 46, 14, 54, 22, 62, 30, 37, 5, 45, 13, 53, 21, 61, 29,
    36, 4, 44, 12, 52, 20, 60, 28, 35, 3, 43, 11, 51, 19, 59, 27,
    34, 2, 42, 10, 50, 18, 58, 26, 33, 1, 41, 9, 49, 17, 57, 25,
};

private const int[] E = {
    32, 1, 2, 3, 4, 5, 4, 5, 6, 7, 8, 9, 8, 9, 10, 11,
    12, 13, 12, 13, 14, 15, 16, 17, 16, 17, 18, 19, 20, 21, 20, 21,
    22, 23, 24, 25, 24, 25, 26, 27, 28, 29, 28, 29, 30, 31, 32, 1,
};

private const int[] P = {
    16, 7, 20, 21, 29, 12, 28, 17, 1, 15, 23, 26, 5, 18, 31, 10,
    2, 8, 24, 14, 32, 27, 3, 9, 19, 13, 30, 6, 22, 11, 4, 25,
};

private const int[] PC1 = {
    57, 49, 41, 33, 25, 17, 9, 1, 58, 50, 42, 34, 26, 18,
    10, 2, 59, 51, 43, 35, 27, 19, 11, 3, 60, 52, 44, 36,
    63, 55, 47, 39, 31, 23, 15, 7, 62, 54, 46, 38, 30, 22,
    14, 6, 61, 53, 45, 37, 29, 21, 13, 5, 28, 20, 12, 4,
};

private const int[] PC2 = {
    14, 17, 11, 24, 1, 5, 3, 28, 15, 6, 21, 10,
    23, 19, 12, 4, 26, 8, 16, 7, 27, 20, 13, 2,
    41, 52, 31, 37, 47, 55, 30, 40, 51, 45, 33, 48,
    44, 49, 39, 56, 34, 53, 46, 42, 50, 36, 29, 32,
};

private const int[] SHIFTS = { 1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1 };

/* The eight S-boxes, each 4 rows of 16, flattened: box * 64 + row * 16 + col. */
private const uint8[] S = {
    14, 4, 13, 1, 2, 15, 11, 8, 3, 10, 6, 12, 5, 9, 0, 7,
    0, 15, 7, 4, 14, 2, 13, 1, 10, 6, 12, 11, 9, 5, 3, 8,
    4, 1, 14, 8, 13, 6, 2, 11, 15, 12, 9, 7, 3, 10, 5, 0,
    15, 12, 8, 2, 4, 9, 1, 7, 5, 11, 3, 14, 10, 0, 6, 13,

    15, 1, 8, 14, 6, 11, 3, 4, 9, 7, 2, 13, 12, 0, 5, 10,
    3, 13, 4, 7, 15, 2, 8, 14, 12, 0, 1, 10, 6, 9, 11, 5,
    0, 14, 7, 11, 10, 4, 13, 1, 5, 8, 12, 6, 9, 3, 2, 15,
    13, 8, 10, 1, 3, 15, 4, 2, 11, 6, 7, 12, 0, 5, 14, 9,

    10, 0, 9, 14, 6, 3, 15, 5, 1, 13, 12, 7, 11, 4, 2, 8,
    13, 7, 0, 9, 3, 4, 6, 10, 2, 8, 5, 14, 12, 11, 15, 1,
    13, 6, 4, 9, 8, 15, 3, 0, 11, 1, 2, 12, 5, 10, 14, 7,
    1, 10, 13, 0, 6, 9, 8, 7, 4, 15, 14, 3, 11, 5, 2, 12,

    7, 13, 14, 3, 0, 6, 9, 10, 1, 2, 8, 5, 11, 12, 4, 15,
    13, 8, 11, 5, 6, 15, 0, 3, 4, 7, 2, 12, 1, 10, 14, 9,
    10, 6, 9, 0, 12, 11, 7, 13, 15, 1, 3, 14, 5, 2, 8, 4,
    3, 15, 0, 6, 10, 1, 13, 8, 9, 4, 5, 11, 12, 7, 2, 14,

    2, 12, 4, 1, 7, 10, 11, 6, 8, 5, 3, 15, 13, 0, 14, 9,
    14, 11, 2, 12, 4, 7, 13, 1, 5, 0, 15, 10, 3, 9, 8, 6,
    4, 2, 1, 11, 10, 13, 7, 8, 15, 9, 12, 5, 6, 3, 0, 14,
    11, 8, 12, 7, 1, 14, 2, 13, 6, 15, 0, 9, 10, 4, 5, 3,

    12, 1, 10, 15, 9, 2, 6, 8, 0, 13, 3, 4, 14, 7, 5, 11,
    10, 15, 4, 2, 7, 12, 9, 5, 6, 1, 13, 14, 0, 11, 3, 8,
    9, 14, 15, 5, 2, 8, 12, 3, 7, 0, 4, 10, 1, 13, 11, 6,
    4, 3, 2, 12, 9, 5, 15, 10, 11, 14, 1, 7, 6, 0, 8, 13,

    4, 11, 2, 14, 15, 0, 8, 13, 3, 12, 9, 7, 5, 10, 6, 1,
    13, 0, 11, 7, 4, 9, 1, 10, 14, 3, 5, 12, 2, 15, 8, 6,
    1, 4, 11, 13, 12, 3, 7, 14, 10, 15, 6, 8, 0, 5, 9, 2,
    6, 11, 13, 8, 1, 4, 10, 7, 9, 5, 0, 15, 14, 2, 3, 12,

    13, 2, 8, 4, 6, 15, 11, 1, 10, 9, 3, 14, 5, 0, 12, 7,
    1, 15, 13, 8, 10, 3, 7, 4, 12, 5, 6, 11, 0, 14, 9, 2,
    7, 11, 4, 1, 9, 12, 14, 2, 0, 6, 10, 13, 15, 3, 5, 8,
    2, 1, 14, 7, 4, 10, 8, 13, 15, 12, 9, 0, 3, 5, 6, 11,
};

// Bits are kept one per byte, most significant first, exactly as the
// 1.x kept them in a list: slow by DES standards and irrelevant
// at two blocks per connection.

private uint8[] to_bits (uint8[] data) {
    var bits = new uint8[data.length * 8];
    for (int i = 0; i < data.length; i++) {
        for (int b = 0; b < 8; b++) {
            bits[i * 8 + b] = (data[i] >> (7 - b)) & 1;
        }
    }
    return bits;
}

private uint8[] to_bytes (uint8[] bits) {
    var bytes = new uint8[bits.length / 8];
    for (int i = 0; i < bytes.length; i++) {
        uint8 value = 0;
        for (int b = 0; b < 8; b++) {
            value = (value << 1) | bits[i * 8 + b];
        }
        bytes[i] = value;
    }
    return bytes;
}

private uint8[] permute (uint8[] bits, int[] table) {
    var result = new uint8[table.length];
    for (int i = 0; i < table.length; i++) {
        result[i] = bits[table[i] - 1];
    }
    return result;
}

private uint8[] rotate (uint8[] half, int shift) {
    var result = new uint8[half.length];
    for (int i = 0; i < half.length; i++) {
        result[i] = half[(i + shift) % half.length];
    }
    return result;
}

private uint8[] subkeys (uint8[] key) {
    var permuted = permute (to_bits (key), PC1);
    uint8[] left = permuted[0:28];
    uint8[] right = permuted[28:56];
    var keys = new uint8[16 * 48];
    for (int round = 0; round < 16; round++) {
        left = rotate (left, SHIFTS[round]);
        right = rotate (right, SHIFTS[round]);
        var joined = new uint8[56];
        Memory.copy (joined, left, 28);
        Memory.copy (&joined[28], right, 28);
        var subkey = permute (joined, PC2);
        Memory.copy (&keys[round * 48], subkey, 48);
    }
    return keys;
}

private uint8[] feistel (uint8[] right, uint8[] keys, int round) {
    var expanded = permute (right, E);
    var bits = new uint8[32];
    for (int box = 0; box < 8; box++) {
        uint8 chunk[6];
        for (int i = 0; i < 6; i++) {
            chunk[i] = expanded[box * 6 + i] ^ keys[round * 48 + box * 6 + i];
        }
        int row = (chunk[0] << 1) | chunk[5];
        int column = (chunk[1] << 3) | (chunk[2] << 2) | (chunk[3] << 1) | chunk[4];
        uint8 value = S[box * 64 + row * 16 + column];
        for (int i = 0; i < 4; i++) {
            bits[box * 4 + i] = (value >> (3 - i)) & 1;
        }
    }
    return permute (bits, P);
}

private uint8[] encrypt_block (uint8[] block, uint8[] keys) {
    var bits = permute (to_bits (block), IP);
    uint8[] left = bits[0:32];
    uint8[] right = bits[32:64];
    for (int round = 0; round < 16; round++) {
        var mixed = feistel (right, keys, round);
        var next = new uint8[32];
        for (int i = 0; i < 32; i++) {
            next[i] = left[i] ^ mixed[i];
        }
        left = right;
        right = next;
    }
    var joined = new uint8[64];
    Memory.copy (joined, right, 32);
    Memory.copy (&joined[32], left, 32);
    return to_bytes (permute (joined, FP));
}

/* DES-ECB over whole 8 byte blocks. */
public uint8[] encrypt_ecb (uint8[] key, uint8[] data) {
    return_val_if_fail (key.length == 8, new uint8[0]);
    return_val_if_fail (data.length % 8 == 0, new uint8[0]);
    var keys = subkeys (key);
    var result = new uint8[data.length];
    for (int i = 0; i < data.length; i += 8) {
        var block = encrypt_block (data[i:i + 8], keys);
        Memory.copy (&result[i], block, 8);
    }
    return result;
}

private uint8 reverse_bits (uint8 value) {
    uint8 result = 0;
    for (int i = 0; i < 8; i++) {
        result = (result << 1) | (value & 1);
        value >>= 1;
    }
    return result;
}

/* A password as the 8 byte, bit-reversed DES key RFB expects: Latin-1,
 * truncated or padded with zeros. A character Latin-1 cannot hold becomes
 * '?', as 1.x made it. */
public uint8[] vnc_key (string password) {
    var key = new uint8[8];
    int index = 0;
    int position = 0;
    unichar c = 0;
    while (position < 8 && password.get_next_char (ref index, out c)) {
        key[position++] = reverse_bits (c <= 0xff ? (uint8) c : '?');
    }
    return key;
}

/* The 16 byte answer to a VNC authentication challenge. */
public uint8[] vnc_response (string password, uint8[] challenge) {
    return_val_if_fail (challenge.length == 16, new uint8[0]);
    return encrypt_ecb (vnc_key (password), challenge);
}

}
