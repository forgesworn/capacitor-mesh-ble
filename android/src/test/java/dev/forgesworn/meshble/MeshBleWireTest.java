package dev.forgesworn.meshble;

import static org.junit.Assert.*;

import java.nio.charset.StandardCharsets;
import java.util.Collections;
import java.util.List;
import org.junit.Test;

public class MeshBleWireTest {

    @Test
    public void freezesTheUnsignedGattWriteBudgetAndFitsTheFullRoomEnvelopeWhenNegotiated() {
        assertEquals(0x14, Byte.toUnsignedInt(MeshBleWire.writeBudgetValue(23)));
        assertEquals(0x4d, Byte.toUnsignedInt(MeshBleWire.writeBudgetValue(80)));
        assertEquals(0xa8, Byte.toUnsignedInt(MeshBleWire.writeBudgetValue(247)));
        assertEquals(0xa8, Byte.toUnsignedInt(MeshBleWire.writeBudgetValue(517)));
        byte[] envelope = new byte[27_540];
        List<byte[]> packets = MeshBleWire.fragment(247, envelope, 9);
        assertFalse(packets.isEmpty());
        assertTrue(packets.stream().allMatch((packet) -> packet.length <= 0xa8));
        MeshBleWire.Reassembly receiver = new MeshBleWire.Reassembly(packets.size());
        for (byte[] packet : packets) assertTrue(receiver.add(MeshBleWire.parse(packet)));
        assertArrayEquals(envelope, receiver.join(32 * 1024));
    }

    @Test
    public void freezesTheSharedFlockAndMeatchatChunkHeader() {
        byte[] payload = "fixture".getBytes(StandardCharsets.UTF_8);
        List<byte[]> chunks = MeshBleWire.fragment(247, payload, 0x01020304);
        assertEquals(1, chunks.size());
        assertArrayEquals(new byte[] { 0x4d, 0x01, 0x01, 0x02, 0x03, 0x04, 0x00, 0x01 }, java.util.Arrays.copyOf(chunks.get(0), 8));
    }

    @Test
    public void extendedHeaderMatchesTheBrowserFixtureAndKeepsLegacyWritesCompatible() {
        byte[] envelope = new byte[3061];
        assertTrue(MeshBleWire.fragment(23, envelope, 0x01020304).isEmpty());
        List<byte[]> chunks = MeshBleWire.fragment(23, envelope, 0x01020304, true);
        assertEquals(307, chunks.size());
        assertArrayEquals(new byte[] { 0x4d, 2, 1, 2, 3, 4, 0, 0, 1, 0x33 }, java.util.Arrays.copyOf(chunks.get(0), 10));
        assertNull(MeshBleWire.parse(chunks.get(0)));
        assertNull(MeshBleWire.parse(java.util.Arrays.copyOf(chunks.get(0), 10), true));
        assertTrue(chunks.stream().allMatch((packet) -> packet.length <= 20));

        byte[] legacy = MeshBleWire.fragment(23, new byte[3060], 1, true).get(0);
        assertArrayEquals(MeshBleWire.parse(legacy).payload(), MeshBleWire.parse(legacy, true).payload());
        assertFalse(MeshBleWire.parse(legacy, true).wide());
    }

    @Test
    public void reassemblesTheLargestEnvelopeAtMinimumMtuAndEnforcesByteLimit() {
        byte[] envelope = new byte[65_536];
        for (int i = 0; i < envelope.length; i++) envelope[i] = (byte) (i % 251);
        List<byte[]> chunks = MeshBleWire.fragment(23, envelope, 0x10203040, true);
        assertEquals(6554, chunks.size());
        Collections.reverse(chunks);
        MeshBleWire.Reassembly receiver = new MeshBleWire.Reassembly(chunks.size(), envelope.length);
        for (byte[] packet : chunks) assertTrue(receiver.add(MeshBleWire.parse(packet, true)));
        assertArrayEquals(envelope, receiver.join(envelope.length));

        MeshBleWire.Reassembly bounded = new MeshBleWire.Reassembly(chunks.size(), envelope.length - 1);
        for (byte[] packet : chunks.subList(0, chunks.size() - 1)) assertTrue(bounded.add(MeshBleWire.parse(packet, true)));
        assertFalse(bounded.add(MeshBleWire.parse(chunks.get(chunks.size() - 1), true)));
    }

    @Test
    public void fragmentsAndReassemblesOutOfOrderInBothDirections() {
        assertRoundTrip("A-to-B:" + "x".repeat(900), 0x10203040);
        assertRoundTrip("B-to-A:" + "y".repeat(700), 0x50607080);
    }

    private static void assertRoundTrip(String text, int id) {
        byte[] bytes = text.getBytes(StandardCharsets.UTF_8);
        List<byte[]> chunks = MeshBleWire.fragment(80, bytes, id);
        assertTrue(chunks.size() > 1);
        Collections.reverse(chunks);
        MeshBleWire.Reassembly reassembly = new MeshBleWire.Reassembly(chunks.size());
        for (byte[] bytesChunk : chunks) assertTrue(reassembly.add(MeshBleWire.parse(bytesChunk)));
        assertArrayEquals(bytes, reassembly.join(8192));
    }

    @Test
    public void malformedChunksFailClosed() {
        assertNull(MeshBleWire.parse(null));
        assertNull(MeshBleWire.parse(new byte[7]));
        assertNull(MeshBleWire.parse(new byte[] { 0x00, 0x01, 0, 0, 0, 1, 0, 1 }));
        assertNull(MeshBleWire.parse(new byte[] { 0x4d, 0x02, 0, 0, 0, 1, 0, 1 }));
        assertNull(MeshBleWire.parse(new byte[] { 0x4d, 0x01, 0, 0, 0, 1, 1, 1 }));
        assertTrue(MeshBleWire.fragment(23, new byte[9000], 1).isEmpty());
    }

    @Test
    public void duplicateChunksAndOversizeJoinAreRejected() {
        List<byte[]> chunks = MeshBleWire.fragment(40, "a bounded message".repeat(10).getBytes(StandardCharsets.UTF_8), 8);
        MeshBleWire.Reassembly reassembly = new MeshBleWire.Reassembly(chunks.size());
        MeshBleWire.Chunk first = MeshBleWire.parse(chunks.get(0));
        assertTrue(reassembly.add(first));
        assertFalse(reassembly.add(first));
        for (int i = 1; i < chunks.size(); i += 1) assertTrue(reassembly.add(MeshBleWire.parse(chunks.get(i))));
        assertNull(reassembly.join(4));
    }

    @Test
    public void seenIdsAreBoundedAndDeduplicate() {
        MeshBleWire.SeenIds seen = new MeshBleWire.SeenIds(2);
        assertTrue(seen.remember("a"));
        assertFalse(seen.remember("a"));
        assertTrue(seen.remember("b"));
        assertTrue(seen.remember("c"));
        assertEquals(2, seen.size());
        assertTrue(seen.remember("a"));
    }

    @Test
    public void arbitrationCreatesExactlyOneBidirectionalPhysicalLink() {
        byte[] a = { 1, 2, 3, 4 };
        byte[] b = { 5, 6, 7, 8 };
        assertFalse(MeshBleWire.shouldInitiate(a, b, "alice", "bob"));
        assertTrue(MeshBleWire.shouldInitiate(b, a, "bob", "alice"));
        byte[] tied = { 9, 9, 9, 9 };
        assertFalse(MeshBleWire.shouldInitiate(tied, tied, "alice", "bob"));
        assertTrue(MeshBleWire.shouldInitiate(tied, tied, "bob", "alice"));
    }

    @Test
    public void directedFramesDeliverAtTargetAndRelayElsewhere() {
        assertTrue(MeshBleWire.shouldDeliver("*", "bob"));
        assertTrue(MeshBleWire.shouldDeliver("bob", "bob"));
        assertFalse(MeshBleWire.shouldDeliver("carol", "bob"));

        assertTrue(MeshBleWire.shouldRelay("*", "bob", 3, 2));
        assertTrue(MeshBleWire.shouldRelay("carol", "bob", 3, 2));
        assertFalse(MeshBleWire.shouldRelay("bob", "bob", 3, 2));
        assertFalse(MeshBleWire.shouldRelay("carol", "bob", 0, 2));
        assertFalse(MeshBleWire.shouldRelay("carol", "bob", 3, 0));
    }

    @Test
    public void rssiIsAttributedOnlyOnADirectNonRelayingLink() {
        // Discreet single-hop mode: the MAC that connected to us is the sender's.
        assertTrue(MeshBleWire.shouldAttributeRssi(0));
        // Any relay budget (crowd/mesh mode): a bound id may be a relayer's MAC or
        // injected over the keyless crowd UUID — never an honest proximity claim.
        assertFalse(MeshBleWire.shouldAttributeRssi(1));
        assertFalse(MeshBleWire.shouldAttributeRssi(3));
    }
}
