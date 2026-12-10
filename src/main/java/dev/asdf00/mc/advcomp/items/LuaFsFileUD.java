package dev.asdf00.mc.advcomp.items;

import dev.asdf00.jluavm.api.userdata.LuaCallable;
import dev.asdf00.jluavm.api.userdata.LuaDeserializer;
import dev.asdf00.jluavm.api.userdata.LuaUserData;
import dev.asdf00.jluavm.exceptions.LuaJavaError;
import dev.asdf00.jluavm.runtime.types.LuaHashMap;
import dev.asdf00.jluavm.runtime.types.LuaObject;
import dev.asdf00.jluavm.utils.ByteArrayBuilder;
import dev.asdf00.jluavm.utils.ByteArrayReader;
import dev.asdf00.mc.advcomp.utils.RuntimeAssert;
import dev.asdf00.mc.advcomp.utils.list.internal.ByteList;
import dev.asdf00.mc.advcomp.utils.list.internal.CharacterList;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Queue;

public class LuaFsFileUD implements LuaUserData {
    private ManagedMassStorageUD parentFilesystemUD;
    private final boolean canRead;
    private final boolean canWrite;
    private final boolean isAppend;
    private final String fsFilePath;
    private final boolean isBinaryMode;
    private int ptr;

    private final boolean autocreate;
    private LuaObject luaIdentity;
    private CharacterList contentsC;
    private ByteList contentsB;

    public LuaFsFileUD(ManagedMassStorageUD parentFilesystemUD, boolean autocreate, String fsFilePath, boolean canRead, boolean canWrite, boolean isAppend,
                       boolean clearFileOnOpen, boolean isBinaryMode) {
        RuntimeAssert.RuntimeAssert(canRead || canWrite, "somehow the handle was nonread and nonwrite");
        RuntimeAssert.RuntimeAssert(!isAppend || canWrite, "somehow append was nonwrite");
        RuntimeAssert.RuntimeAssert(!isAppend || !canRead, "somehow append was readable");

        this.autocreate = autocreate;
        this.parentFilesystemUD = parentFilesystemUD;
        this.fsFilePath = fsFilePath;
        this.canRead = canRead;
        this.canWrite = canWrite;
        this.isAppend = isAppend;
        this.isBinaryMode = isBinaryMode;

        if (parentFilesystemUD != null) // if null, then we are loading --> defer the init
            finishInit(clearFileOnOpen);
    }

    private void initContentList() {
        if (isBinaryMode)
            contentsB = new ByteList();
        else
            contentsC = new CharacterList();
    }

    private void finishInit(boolean clearFileOnOpen) {
        var realDiskFilePath = parentFilesystemUD.getRealFsPath(fsFilePath);
        var exists = Files.isRegularFile(realDiskFilePath);

        if (!exists) {
            if (autocreate) { // simply act as if we had read the contents
                initContentList();
            } else {
                throw new IllegalStateException("somehow a file in the filesystem was missing even though it should be there");
            }
        } else {
            try {
                initContentList();
                if (!clearFileOnOpen) {
                    var rawBytes = Files.readAllBytes(realDiskFilePath);
                    if (isBinaryMode)
                        contentsB.addAllBytes(rawBytes);
                    else
                        contentsC.addAllChars(new String(rawBytes, StandardCharsets.UTF_8).toCharArray());
                }
            } catch (IOException e) {
                throw new RuntimeException(e);
            }
        }

        var maxLength = isBinaryMode ? contentsB.size() : contentsC.size();
        ptr = isAppend ? maxLength : 0; // in the deserialization-case, the ptr value will be overwritten later
        parentFilesystemUD.onFileHandleOpened(fsFilePath, this);

        // if we concluded the filehandle is good, create the actual file on disk so that it shows up in list()
        if (!exists) {
            try {
                Files.createFile(realDiskFilePath);
            } catch (IOException e) {
                throw new RuntimeException(e);
            }
        }
    }

    private void throwIfFilehandleClosed() {
        if (contentsB == null && contentsC == null) throw new LuaJavaError("filehandle is already closed");
    }

    @LuaCallable
    public LuaObject read(int count) {
        throwIfFilehandleClosed();
        if (!canRead) throw new LuaJavaError("filehandle is writeonly!");
        if (count == -1)
            count = Integer.MAX_VALUE;
        else if (count < -1) {
            throw new LuaJavaError("read length %d is invalid. must be >= -1".formatted(count));
        }

        var contentsSize = isBinaryMode ? contentsB.size() : contentsC.size();
        if (ptr >= contentsSize)
            return LuaObject.NIL;


        var ptrIncrement = 0;

        LuaObject rv;
        if (isBinaryMode) {
            var byteBuilder = new ArrayList<LuaObject>(Math.min(contentsSize - ptr, count)); // could be a lotttt more efficient
            for (long i = ptr; i < Math.min(contentsSize, (long) ptr + (long) count); i++) { // needs to be long so that ptr+int32.maxVal doesnt overflow
                byteBuilder.add(LuaObject.of(contentsB.get((int) i) & 0xFF));
                ptrIncrement++;
            }
            rv = LuaObject.tableFromArray(byteBuilder.toArray(LuaObject[]::new));
        } else {
            var sb = new StringBuilder(Math.min(contentsSize - ptr, count));
            for (long i = ptr; i < Math.min(contentsSize, (long) ptr + (long) count); i++) { // needs to be long so that ptr+int32.maxVal doesnt overflow
                sb.append(contentsC.get((int) i));
                ptrIncrement++;
            }
            rv = LuaObject.of(sb.toString());
        }
        ptr += ptrIncrement;

        return rv;
    }

    @LuaCallable
    public void write(LuaObject arg) { // make sure this operation fails if we dont have enough space
        throwIfFilehandleClosed();
        if (!canWrite) throw new LuaJavaError("filehandle is readonly!");

        if (isBinaryMode) {
            if (!arg.isType(LuaObject.Types.TABLE))
                throw new LuaJavaError("Expected argument 1 to be of type table (file was opened in binary mode)");

            var s = (LuaHashMap) arg.refVal;
            int key = 1;
            while (true) {
                var byteValueLua = s.getOrDefault(LuaObject.of(key), LuaObject.NIL);
                if (byteValueLua == LuaObject.NIL) break; // no more stuff to write

                if (!byteValueLua.isType(LuaObject.Types.LONG))
                    throw new LuaJavaError("binary data must be a table of integer numbers in range [0, 255]. Invalid type at index %s.".formatted(key));

                var byteValue = byteValueLua.lVal;
                if (byteValue < 0 || byteValue > 255)
                    throw new LuaJavaError("binary data must be a table of integer numbers in range [0, 255]. Invalid value at index %s.".formatted(key));

                if (ptr < contentsB.size()) // index already exists -> overwrite
                    contentsB.set(ptr, (byte) byteValue);
                else // or just add it
                    contentsB.add((byte) byteValue);

                ptr++;
                key++;
            }
        } else {
            if (!arg.isType(LuaObject.Types.STRING))
                throw new LuaJavaError("Expected argument 1 to be of type string (file was opened in text mode)");

            var s = arg.getString();
            for (int i = 0; i < s.length(); i++) {
                if (ptr < contentsC.size()) // index already exists -> overwrite
                    contentsC.set(ptr, s.charAt(i));
                else // or just add it
                    contentsC.add(s.charAt(i));

                ptr++;
            }
        }
    }

    @LuaCallable
    public int seek(String relativeTo, int offset) {
        if (!canWrite) throw new LuaJavaError("filehandle is readonly!");
        if (isAppend) throw new LuaJavaError("filehandle can only append!");

        var contentsSize = isBinaryMode ? contentsB.size() : contentsC.size();
        var oldPtr = ptr;
        int newPtr;
        switch (relativeTo) {
            case "start" -> newPtr = offset;
            case "end" -> newPtr = contentsSize - offset;
            case "relative" -> newPtr = ptr + offset;
            default -> throw new LuaJavaError("invalid seek mode '%s' given (argument #1).".formatted(relativeTo));
        }

        if (newPtr < 0 || newPtr > contentsSize)
            throw new LuaJavaError("resulting seek position is out of bounds (%d)!".formatted(newPtr));

        ptr = newPtr;
        return oldPtr;
    }

    /**
     * truncates the file to a length of zero
     */
    public void clear() {
        throwIfFilehandleClosed();
        if (isBinaryMode) {
            assert contentsB != null;
            contentsB.clear();
        } else {
            contentsC.clear();
        }
    }

    @LuaCallable
    public void flush() {
        throwIfFilehandleClosed();
        if (!canWrite)
            throw new LuaJavaError("cannot call flush on a readonly handle");


        // extra space needed in case we create the file
        var realFsPath = parentFilesystemUD.getRealFsPath(fsFilePath);
        try {
            var bytesToWrite = isBinaryMode ? contentsB.toByteArray() : new String(contentsC.toCharArray()).getBytes(StandardCharsets.UTF_8);
            long filenameSpaceNeeded = bytesToWrite.length;
            if (Files.exists(realFsPath)) // if the file already exists, compute the size difference 'new-old'
                filenameSpaceNeeded += -Files.size(realFsPath);
            else // if it does not already exist, compute newSize+newFilenameLength
                filenameSpaceNeeded += Path.of(fsFilePath).getFileName().toString().length();

            parentFilesystemUD.assertHaveEnoughExtraSpace((int) filenameSpaceNeeded);
            Files.write(realFsPath, bytesToWrite);
        } catch (IOException e) {
            throw new RuntimeException(e);
        }
    }

    @LuaCallable
    public void close() {
        throwIfFilehandleClosed();
        parentFilesystemUD.onFileHandleClosed(fsFilePath, this);
        if (canWrite)
            flush();
        contentsC = null;
        contentsB = null;
    }

    public void closeForDeletion() { // a simpler version of 'close' which doesnt even save; this is for deletion only
        RuntimeAssert.RuntimeAssert(contentsC != null || contentsB != null, "somehow handle was already closed?");
        contentsC = null;
        contentsB = null;
        parentFilesystemUD.onFileHandleClosed(fsFilePath, this);
    }

    @Override
    public byte[] luaSerialize(List<byte[]> serialData, Map<LuaObject, Integer> mappedObjs, Object additionalData) {
        return new ByteArrayBuilder()
                .append(LuaObject.of(parentFilesystemUD).serialize(serialData, mappedObjs, additionalData))
                .append(fsFilePath)
                .append(canRead)
                .append(canWrite)
                .append(isAppend)
                .append(ptr)
                .append(isBinaryMode)
                .toArray();
    }

    @LuaDeserializer
    public static LuaFsFileUD luaDeserialize(LuaObject[] objs, ByteArrayReader reader, Queue<Runnable> postActions, Object additionalData) {
        var parentFs = objs[reader.readInt()];
        var filePath = reader.readString();
        var bRead = reader.readBool();
        var bWrite = reader.readBool();
        var bAppend = reader.readBool();
        var ptr = reader.readInt();
        var bIsBinaryMode = reader.readBool();

        // dont autocreate as the file should exist already at this point
        var rv = new LuaFsFileUD(null, false, filePath, bRead, bWrite, bAppend, false, bIsBinaryMode);
        postActions.add(() -> {
            rv.parentFilesystemUD = ((ManagedMassStorageUD) parentFs.refVal);
            rv.finishInit(false);
            rv.ptr = ptr; // set ptr afterwards as it gets modified by the init function
        });
        return rv;
    }

    @Override
    public LuaObject getSelfAsLuaObject() {
        return luaIdentity;
    }

    @Override
    public void setSelfAsLuaObject(LuaObject self) {
        this.luaIdentity = self;
    }

    public long getUnflushedSize() {
        return fsFilePath.length();
    }
}