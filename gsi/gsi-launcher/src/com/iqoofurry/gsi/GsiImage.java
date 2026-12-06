package com.iqoofurry.gsi;

import java.io.BufferedInputStream;
import java.io.DataInputStream;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.RandomAccessFile;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.function.BooleanSupplier;
import java.util.zip.CRC32;

/** Подготавливает raw ext4 из обычного или Android sparse .img. */
final class GsiImage {
    private static final int SPARSE_MAGIC = 0xed26ff3a;
    private static final int SPARSE_HEADER_SIZE = 28;
    private static final int CHUNK_HEADER_SIZE = 12;
    private static final int EXT4_SUPERBLOCK_OFFSET = 1024;
    private static final int EXT4_SUPERBLOCK_SIZE = 1024;

    interface Progress {
        void copied(long done, long total) throws IOException;
    }

    private GsiImage() {}

    static long prepare(InputStream source, long sourceSize, File target,
                        BooleanSupplier cancelled, Progress progress) throws IOException {
        DataInputStream in = new DataInputStream(new BufferedInputStream(source));
        try (RandomAccessFile out = new RandomAccessFile(target, "rw")) {
            out.setLength(0);
            byte[] magic = new byte[4];
            in.readFully(magic);
            if (littleEndian(magic).getInt() == SPARSE_MAGIC) {
                expandSparse(in, out, cancelled, progress);
            } else {
                copyRaw(in, out, magic, sourceSize, cancelled, progress);
            }
            validateExt4(out);
            out.getFD().sync();
            return out.length();
        }
    }

    private static void copyRaw(DataInputStream in, RandomAccessFile out, byte[] magic,
                                long size, BooleanSupplier cancelled, Progress progress)
            throws IOException {
        byte[] header = new byte[EXT4_SUPERBLOCK_OFFSET + EXT4_SUPERBLOCK_SIZE];
        System.arraycopy(magic, 0, header, 0, magic.length);
        in.readFully(header, magic.length, header.length - magic.length);
        ext4Size(littleEndian(header), EXT4_SUPERBLOCK_OFFSET);

        out.write(header);
        long done = header.length;
        progress.copied(done, size);
        byte[] buf = new byte[256 * 1024];
        int n;
        while ((n = in.read(buf)) != -1) {
            checkCancelled(cancelled);
            out.write(buf, 0, n);
            done += n;
            progress.copied(done, size);
        }
        if (size >= 0 && done != size) throw new IOException("Размер .img изменился при чтении");
    }

    private static void expandSparse(DataInputStream in, RandomAccessFile out,
                                     BooleanSupplier cancelled, Progress progress) throws IOException {
        byte[] headerBytes = new byte[SPARSE_HEADER_SIZE - 4];
        in.readFully(headerBytes);
        ByteBuffer header = littleEndian(headerBytes);
        int major = Short.toUnsignedInt(header.getShort());
        header.getShort(); // minor
        int fileHeaderSize = Short.toUnsignedInt(header.getShort());
        int chunkHeaderSize = Short.toUnsignedInt(header.getShort());
        long blockSize = uint(header.getInt());
        long totalBlocks = uint(header.getInt());
        long chunks = uint(header.getInt());
        long imageChecksum = uint(header.getInt());
        requireSparse(major == 1 && fileHeaderSize >= SPARSE_HEADER_SIZE
                && chunkHeaderSize >= CHUNK_HEADER_SIZE && blockSize > 0 && blockSize % 4 == 0
                && totalBlocks > 0 && totalBlocks <= Long.MAX_VALUE / blockSize);
        skipFully(in, fileHeaderSize - SPARSE_HEADER_SIZE);

        long total = totalBlocks * blockSize;
        progress.copied(0, total);
        byte[] chunkBytes = new byte[CHUNK_HEADER_SIZE];
        byte[] buf = new byte[256 * 1024];
        byte[] zeroes = new byte[buf.length];
        CRC32 crc = new CRC32();
        long done = 0;
        for (long i = 0; i < chunks; i++) {
            checkCancelled(cancelled);
            in.readFully(chunkBytes);
            ByteBuffer chunk = littleEndian(chunkBytes);
            int type = Short.toUnsignedInt(chunk.getShort());
            chunk.getShort(); // reserved
            long blocks = uint(chunk.getInt());
            long chunkSize = uint(chunk.getInt()) - chunkHeaderSize;
            requireSparse(blocks <= (total - done) / blockSize);
            long bytes = blocks * blockSize;
            skipFully(in, chunkHeaderSize - CHUNK_HEADER_SIZE);

            switch (type) {
                case 0xcac1: // RAW
                    requireSparse(chunkSize == bytes);
                    done = writeChunk(in, out, buf, bytes, done, total, true, crc, cancelled, progress);
                    break;
                case 0xcac2: // FILL
                    requireSparse(chunkSize == 4);
                    in.readFully(buf, 0, 4);
                    for (int filled = 4; filled < buf.length; filled *= 2) {
                        System.arraycopy(buf, 0, buf, filled, filled);
                    }
                    done = writeChunk(in, out, buf, bytes, done, total, false, crc, cancelled, progress);
                    break;
                case 0xcac3: // DONT_CARE
                    requireSparse(chunkSize == 0);
                    out.seek(done + bytes);
                    while (bytes > 0) {
                        checkCancelled(cancelled);
                        int n = (int) Math.min(bytes, zeroes.length);
                        crc.update(zeroes, 0, n);
                        bytes -= n;
                        done += n;
                        progress.copied(done, total);
                    }
                    break;
                case 0xcac4: // CRC32
                    requireSparse(chunkSize == 4 && bytes == 0);
                    long expected = uint(Integer.reverseBytes(in.readInt()));
                    requireSparse(crc.getValue() == expected);
                    break;
                default:
                    throw new IOException("Неизвестный тип блока Android sparse");
            }
        }
        requireSparse(done == total && in.read() == -1);
        requireSparse(imageChecksum == 0 || imageChecksum == crc.getValue());
        out.setLength(total);
    }

    private static long writeChunk(DataInputStream in, RandomAccessFile out, byte[] buf, long bytes,
                                   long done, long total, boolean raw, CRC32 crc,
                                   BooleanSupplier cancelled, Progress progress) throws IOException {
        while (bytes > 0) {
            checkCancelled(cancelled);
            int n = (int) Math.min(bytes, buf.length);
            if (raw) in.readFully(buf, 0, n);
            out.write(buf, 0, n);
            crc.update(buf, 0, n);
            bytes -= n;
            done += n;
            progress.copied(done, total);
        }
        return done;
    }

    private static void validateExt4(RandomAccessFile out) throws IOException {
        byte[] superblock = new byte[EXT4_SUPERBLOCK_SIZE];
        out.seek(EXT4_SUPERBLOCK_OFFSET);
        out.readFully(superblock);
        if (ext4Size(littleEndian(superblock), 0) > out.length()) {
            throw new IOException("Образ ext4 обрезан");
        }
    }

    private static long ext4Size(ByteBuffer block, int offset) throws IOException {
        int magic = Short.toUnsignedInt(block.getShort(offset + 0x38));
        int blockShift = block.getInt(offset + 0x18);
        if (magic != 0xef53 || blockShift < 0 || blockShift > 6) {
            throw new IOException("Требуется системный .img с файловой системой ext4");
        }
        long blockSize = 1024L << blockShift;
        long blocks = uint(block.getInt(offset + 0x04));
        if ((block.getInt(offset + 0x60) & 0x80) != 0) {
            blocks |= uint(block.getInt(offset + 0x150)) << 32;
        }
        if (blocks <= 0 || blocks > Long.MAX_VALUE / blockSize) {
            throw new IOException("Некорректный размер файловой системы ext4");
        }
        return blocks * blockSize;
    }

    private static void checkCancelled(BooleanSupplier cancelled) throws IOException {
        if (cancelled.getAsBoolean()) throw new IOException("Импорт отменён");
    }

    private static void skipFully(DataInputStream in, int bytes) throws IOException {
        // Заголовки ограничены 16 битами. Чтение обнаруживает обрезанный файл.
        if (bytes > 0) in.readFully(new byte[bytes]);
    }

    private static ByteBuffer littleEndian(byte[] bytes) {
        return ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN);
    }

    private static long uint(int value) {
        return Integer.toUnsignedLong(value);
    }

    private static void requireSparse(boolean valid) throws IOException {
        if (!valid) throw new IOException("Повреждённый или неподдерживаемый Android sparse .img");
    }
}
