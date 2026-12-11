package dev.forgesworn.meshble;

import java.io.ByteArrayOutputStream;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/** Pure wire mechanics shared by the Android radio and deterministic JVM tests. */
final class MeshBleWire {

    static final byte CHUNK_MAGIC = 0x4d;
    static final byte CHUNK_VERSION = 0x01;
    static final byte WIDE_CHUNK_VERSION = 0x02;
    static final int CHUNK_HEADER_BYTES = 8;
    static final int WIDE_CHUNK_HEADER_BYTES = 10;
    static final int DEFAULT_MAX_CHUNK_PAYLOAD = 160;
    static final int DEFAULT_MAX_CHUNKS = 255;
    static final int MAX_ENVELOPE_BYTES = 65_536;
    static final int MAX_WIDE_CHUNKS = (MAX_ENVELOPE_BYTES + 9) / 10;
    static final int MAX_PACKET_BYTES = CHUNK_HEADER_BYTES + DEFAULT_MAX_CHUNK_PAYLOAD;

    private MeshBleWire() {}

    /** Maximum complete characteristic value for the ATT write request. */
    static byte writeBudgetValue(int mtu) {
        return (byte) Math.min(MAX_PACKET_BYTES, Math.max(23, mtu) - 3);
    }

    static List<byte[]> fragment(int mtu, byte[] envelope, int messageId) {
        return fragment(mtu, envelope, messageId, false);
    }

    static List<byte[]> fragment(int mtu, byte[] envelope, int messageId, boolean allowWide) {
        if (envelope == null || envelope.length == 0 || envelope.length > MAX_ENVELOPE_BYTES) return List.of();
        int writeBytes = Byte.toUnsignedInt(writeBudgetValue(mtu));
        boolean wide = envelope.length > (writeBytes - CHUNK_HEADER_BYTES) * DEFAULT_MAX_CHUNKS;
        if (wide && !allowWide) return List.of();
        int header = wide ? WIDE_CHUNK_HEADER_BYTES : CHUNK_HEADER_BYTES;
        int payloadBytes = writeBytes - header;
        int total = (envelope.length + payloadBytes - 1) / payloadBytes;

        List<byte[]> chunks = new ArrayList<>(total);
        for (int index = 0; index < total; index += 1) {
            int from = index * payloadBytes;
            int to = Math.min(envelope.length, from + payloadBytes);
            byte[] chunk = new byte[header + to - from];
            chunk[0] = CHUNK_MAGIC;
            chunk[1] = wide ? WIDE_CHUNK_VERSION : CHUNK_VERSION;
            chunk[2] = (byte) ((messageId >>> 24) & 0xff);
            chunk[3] = (byte) ((messageId >>> 16) & 0xff);
            chunk[4] = (byte) ((messageId >>> 8) & 0xff);
            chunk[5] = (byte) (messageId & 0xff);
            if (wide) {
                chunk[6] = (byte) (index >>> 8);
                chunk[7] = (byte) index;
                chunk[8] = (byte) (total >>> 8);
                chunk[9] = (byte) total;
            } else {
                chunk[6] = (byte) index;
                chunk[7] = (byte) total;
            }
            System.arraycopy(envelope, from, chunk, header, to - from);
            chunks.add(chunk);
        }
        return chunks;
    }

    static Chunk parse(byte[] bytes) {
        return parse(bytes, false);
    }

    static Chunk parse(byte[] bytes, boolean allowWide) {
        if (bytes == null || bytes.length <= CHUNK_HEADER_BYTES || bytes.length > MAX_PACKET_BYTES || bytes[0] != CHUNK_MAGIC) return null;
        boolean wide = bytes[1] == WIDE_CHUNK_VERSION;
        int header = wide ? WIDE_CHUNK_HEADER_BYTES : CHUNK_HEADER_BYTES;
        if (bytes[1] != CHUNK_VERSION && (!wide || !allowWide || bytes.length <= header)) return null;
        int id = ((bytes[2] & 0xff) << 24) | ((bytes[3] & 0xff) << 16) | ((bytes[4] & 0xff) << 8) | (bytes[5] & 0xff);
        int index = wide ? unsignedShort(bytes, 6) : Byte.toUnsignedInt(bytes[6]);
        int total = wide ? unsignedShort(bytes, 8) : Byte.toUnsignedInt(bytes[7]);
        if (index >= total || total > MAX_WIDE_CHUNKS) return null;
        return new Chunk(id, index, total, wide, Arrays.copyOfRange(bytes, header, bytes.length));
    }

    private static int unsignedShort(byte[] bytes, int offset) {
        return (Byte.toUnsignedInt(bytes[offset]) << 8) | Byte.toUnsignedInt(bytes[offset + 1]);
    }

    static boolean shouldInitiate(byte[] localTie, byte[] remoteTie, String localId, String remoteId) {
        int length = Math.min(localTie == null ? 0 : localTie.length, remoteTie == null ? 0 : remoteTie.length);
        for (int i = 0; i < length; i += 1) {
            int compared = Integer.compare(localTie[i] & 0xff, remoteTie[i] & 0xff);
            if (compared != 0) return compared > 0;
        }
        int lengthCompared = Integer.compare(localTie == null ? 0 : localTie.length, remoteTie == null ? 0 : remoteTie.length);
        if (lengthCompared != 0) return lengthCompared > 0;
        return String.valueOf(localId).compareTo(String.valueOf(remoteId)) > 0;
    }

    static boolean shouldDeliver(String target, String selfId) {
        return "*".equals(target) || String.valueOf(selfId).equals(target);
    }

    static boolean shouldRelay(String target, String selfId, int localRelayHops, int remainingHops) {
        return localRelayHops > 0 && remainingHops > 0 && ("*".equals(target) || !String.valueOf(selfId).equals(target));
    }

    /**
     * May an RSSI sample be attributed to the peer id bound to the MAC it arrived on?
     * Only on a DIRECT link — i.e. when this device does not relay ({@code
     * localRelayHops == 0}, the discreet single-hop mode). The moment relaying is on
     * (crowd/mesh mode) attribution stops being honest two ways: a frame that crossed
     * a hop binds its self-declared origin id to the RELAYER's MAC, not the sender's;
     * and the crowd discovery UUID is keyless, so any nearby device can inject an
     * origin id to bind its own MAC to a chosen identity. Neither is proximity to the
     * named peer, so attribution — and therefore the whole RSSI-proximity signal — is
     * suppressed while relaying. Discreet mode keeps it (seed-keyed UUID, no relay:
     * the binding reflects the MAC that connected to us directly).
     */
    static boolean shouldAttributeRssi(int localRelayHops) {
        return localRelayHops == 0;
    }

    record Chunk(int messageId, int index, int total, boolean wide, byte[] payload) {}

    static final class Reassembly {

        private final int total;
        private final int maxBytes;
        private int bytes;
        private final Map<Integer, byte[]> chunks = new LinkedHashMap<>();

        Reassembly(int total) {
            this(total, MAX_ENVELOPE_BYTES);
        }

        Reassembly(int total, int maxBytes) {
            if (total < 1 || total > MAX_WIDE_CHUNKS || total > maxBytes) throw new IllegalArgumentException("invalid chunk total");
            this.total = total;
            this.maxBytes = maxBytes;
        }

        boolean add(Chunk chunk) {
            if (chunk == null || chunk.total() != total || chunk.index() < 0 || chunk.index() >= total) return false;
            if (chunks.containsKey(chunk.index()) || chunk.payload().length > maxBytes - bytes) return false;
            chunks.put(chunk.index(), chunk.payload());
            bytes += chunk.payload().length;
            return true;
        }

        boolean contains(int index) {
            return chunks.containsKey(index);
        }

        boolean complete() {
            return chunks.size() == total;
        }

        byte[] join(int maxBytes) {
            if (!complete()) return null;
            ByteArrayOutputStream output = new ByteArrayOutputStream();
            for (int index = 0; index < total; index += 1) {
                byte[] part = chunks.get(index);
                if (part == null || output.size() + part.length > maxBytes) return null;
                output.write(part, 0, part.length);
            }
            return output.toByteArray();
        }
    }

    static final class SeenIds {

        private final int capacity;
        private final LinkedHashMap<String, Boolean> ids = new LinkedHashMap<>();

        SeenIds(int capacity) {
            if (capacity < 1) throw new IllegalArgumentException("capacity must be positive");
            this.capacity = capacity;
        }

        synchronized boolean remember(String id) {
            if (id == null || id.isBlank() || ids.containsKey(id)) return false;
            ids.put(id, Boolean.TRUE);
            while (ids.size() > capacity) ids.remove(ids.keySet().iterator().next());
            return true;
        }

        synchronized int size() {
            return ids.size();
        }
    }
}
