package dev.asdf00.mc.advcomp.lua.components;

import dev.asdf00.jluavm.api.userdata.LuaCallable;
import dev.asdf00.jluavm.api.userdata.LuaDeserializer;
import dev.asdf00.jluavm.api.userdata.LuaExposed;
import dev.asdf00.jluavm.api.userdata.LuaUserData;
import dev.asdf00.jluavm.exceptions.LuaJavaError;
import dev.asdf00.jluavm.runtime.types.LuaObject;
import dev.asdf00.jluavm.runtime.utils.UDTranslators;
import dev.asdf00.jluavm.utils.ByteArrayBuilder;
import dev.asdf00.jluavm.utils.ByteArrayReader;
import dev.asdf00.mc.advcomp.blocks.screen.ScreenBlockEntity;
import dev.asdf00.mc.advcomp.lua.vm.LuaVirtualMachine;

import java.nio.charset.StandardCharsets;
import java.util.*;

public final class TextBufferUD implements LuaUserData {
    private static final char[] EMPTY_CHAR_ARRAY = new char[0];
    private static final byte[] EMPTY_BYTE_ARRAY = new byte[0];

    @LuaExposed(LuaExposed.Policy.READ)
    public int width;
    @LuaExposed(LuaExposed.Policy.READ)
    public int height;
    @LuaExposed(LuaExposed.Policy.READ)
    public boolean isAlive;

    private GpuUD gpuUD;
    private LuaObject luaSelf = null;

    /**
     * The bits in the foreground color are inverted for performance reasons.
     */
    private byte[] foregroundColor; // TODO: not yet serialized
    private byte[] backgroundColor; // TODO: not yet serialized
    private char[] text;
    private int lStart;

    public TextBufferUD(int width, int height, GpuUD gpuUD) {
        this(width, height, gpuUD, true, 0);
    }

    private TextBufferUD(int width, int height, GpuUD gpuUD, boolean isAlive, int lStart) {
        this.width = width;
        this.height = height;
        this.gpuUD = gpuUD;
        this.isAlive = isAlive;
        this.foregroundColor = new byte[width * height];
        this.backgroundColor = new byte[width * height];
        this.text = new char[width * height];
        this.lStart = lStart;
    }

    @LuaCallable
    public String getTextAsString() {
        var guiTextSb = new StringBuilder();
        for (int line = 0; line < height; line++) {
            int actualLine = (lStart + line) % height;
            String lineText = String.valueOf(text, actualLine * width, width)
                                      .replaceAll("[\0-\\x19]", " ")
                                      .replace((char) -1, ' ').stripTrailing() + "\n";
            guiTextSb.append(lineText);
        }
        return guiTextSb.toString();
    }

    @LuaCallable
    public void free() {
        gpuUD.onBufferFreed(this);
        isAlive = false;
        // now we are safe to drop the memory backing this buffer.
        width = height = 0;
        backgroundColor = EMPTY_BYTE_ARRAY;
        foregroundColor = EMPTY_BYTE_ARRAY;
        text = EMPTY_CHAR_ARRAY;
        // clear screens on client
        gpuUD.acVm.dirtyBuffer(this);
    }

    @LuaCallable
    public byte getFg(int x, int y) {
        return foregroundColor[calcIdx(x, y)];
    }

    @LuaCallable
    public byte getBg(int x, int y) {
        return backgroundColor[calcIdx(x, y)];
    }

    @LuaCallable
    public char getText(int x, int y) {
        return text[calcIdx(x, y)];
    }

    @LuaCallable
    public void set(int x, int y, LuaObject lval, LuaObject lfg, LuaObject lbg) {
        int idx = calcIdx(x, y);
        char val = lval.isNil() ? (char) -1 : UDTranslators.lo2c(lval);
        byte fg = lfg.isNil() ? -1 : UDTranslators.lo2b(lfg);
        byte bg = lbg.isNil() ? -1 : UDTranslators.lo2b(lbg);
        if (!lval.isNil()) {
            text[idx] = val;
        }
        if (lfg.isNil()) {
            foregroundColor[idx] = (byte) ~fg;
        }
        if (lbg.isNil()) {
            backgroundColor[idx] = bg;
        }
        gpuUD.acVm.dirtyBuffer(this);
    }

    @LuaCallable
    public void rotRows(int cnt) {
        luaGuarantee(cnt < height && cnt >= -height, "line out of bounds");
        cnt = cnt < 0 ? height - cnt : cnt;
        lStart = (lStart + cnt) % height;
        gpuUD.acVm.dirtyBuffer(this);
    }

    @LuaCallable
    public void clearRow(int line) {
        luaGuarantee(line < height && line >= -height, "line out of bounds");
        line = line < 0 ? height - line : line;
        int target = ((lStart + line) % height) * width;
        Arrays.fill(text, target, target + (width - 1), '\0');
        Arrays.fill(foregroundColor, target, target + (width - 1), (byte) 0);
        Arrays.fill(backgroundColor, target, target + (width - 1), (byte) 0);
        gpuUD.acVm.dirtyBuffer(this);
    }

    @LuaCallable
    public void newline() {
        clearRow(0);
        rotRows(1);
    }

    @LuaCallable
    public LuaObject[] pasteText(String uText) {
        return pasteText(0, 0, uText);
    }

    @LuaCallable
    public LuaObject[] pasteText(int x, int y, String uText) {
        return pasteText(x, y, PasteMode.STOP, uText);
    }

    @LuaCallable
    public LuaObject[] pasteText(int x, int y, PasteMode mode, String uText) {
        // we allow instant line spilling
        luaGuarantee(x <= width && x >= -width, "x out of bounds");
        luaGuarantee(y < height && y >= -height, "y out of bounds");
        x = x < 0 ? width - x : x;
        y = y < 0 ? height - y : y;

        int printed = 0;
        while (printed < uText.length()) {
            // paste as much text into the current line as there is space in the buffer
            boolean endedOnNewLine = false;
            lineLoop:
            while (printed < uText.length() && x <= width) {
                char toPrint = uText.charAt(printed++);
                switch (toPrint) {
                    case '\n' -> {
                        if (mode.clearRestOnNewLine) {
                            // we erase the rest of the line
                            while (x < width) {
                                text[rawCalcIdx(x++, y)] = '\0';
                            }
                        }
                        endedOnNewLine = true;
                        break lineLoop;
                    }
                    case '\r' -> {
                        // workaround for a \r\n lineendings in windows multiline strings being replaced with all \0
                        if (printed < uText.length() && uText.charAt(printed) != '\n') {
                            // carriage return jumps back to the start of the line
                            x = 0;
                        }
                    }
                    case '\b' -> {
                        if (x > 0) {
                            text[rawCalcIdx(--x, y)] = '\0';
                        }
                    }
                    case '\t' -> {
                        // line is possibly full
                        if (x == width) {
                            printed--;
                            break lineLoop;
                        }
                        text[rawCalcIdx(x++, y)] = ' ';
                        while (x % 4 != 0 && x < width) {
                            text[rawCalcIdx(x++, y)] = ' ';
                        }
                    }
                    default -> {
                        // line is possibly full
                        if (x == width) {
                            printed--;
                            break lineLoop;
                        }
                        text[rawCalcIdx(x++, y)] = toPrint;
                    }
                }
            }

            // handle transition to next line

            if (mode.lineMode == PasteMode.LineMode.SINGLE) {
                // we do not care about other lines, we are done here
                break;
            }

            if (endedOnNewLine) {
                y = moveCursorToNewLine(mode.lineMode, y);
                x = 0;
            } else if (printed < uText.length()) {
                // not ended on \n but there is still stuff to print
                if (uText.charAt(printed) == '\n') {
                    // this is a perfect line ending
                    printed++;
                    y = moveCursorToNewLine(mode.lineMode, y);
                    x = 0;
                } else {
                    // there is still stuff left in the given line, possibly clip
                    if (!mode.spillOnBufferLineEnd) {
                        // we need to clip the rest of the line until we run into a '\n'
                        while (printed < uText.length() && uText.charAt(printed++) != '\n') ;
                        // here we either just passed a '\n' or we are at the end of the text
                        if (printed != uText.length()) {
                            // if we encountered a \n we need to update x and y
                            y = moveCursorToNewLine(mode.lineMode, y);
                            x = 0;
                        }
                    } else {
                        // stuff is spilling into the next line
                        y = moveCursorToNewLine(mode.lineMode, y);
                        x = 0;
                    }
                }
            }

            if (mode.lineMode == PasteMode.LineMode.MULTI) {
                // we might now be at the bottom end of the buffer
                if (y == height) {
                    break;
                }
            }
        }
        gpuUD.acVm.dirtyBuffer(this);
        return new LuaObject[]{LuaObject.of(x), LuaObject.of(y)};
    }

    private int moveCursorToNewLine(PasteMode.LineMode lineMode, int y) {
        if (lineMode == PasteMode.LineMode.SCROLL && y == height - 1) {
            // if we are in the bottom line of the buffer, scroll the buffer for the newline
            newline();
            return y;
        } else {
            return y + 1;
        }
    }

    private int calcIdx(int x, int y) {
        luaGuarantee(x < width && x >= -width, "x out of bounds");
        luaGuarantee(y < height && y >= -height, "y out of bounds");
        return unsafeCalcIdx(x, y);
    }

    private int unsafeCalcIdx(int x, int y) {
        x = x < 0 ? width - x : x;
        y = y < 0 ? height - y : y;
        return rawCalcIdx(x, y);
    }

    private int rawCalcIdx(int x, int y) {
        return ((lStart + y) % height) * width + x;
    }

    private static void luaGuarantee(boolean condition, String msg) {
        if (!condition) {
            throw new LuaJavaError(msg);
        }
    }

    @Override
    public byte[] luaSerialize(List<byte[]> serialData, Map<LuaObject, Integer> mappedObjs, Object additionalData) {
        byte[] txtBytes = new String(this.text).getBytes(StandardCharsets.UTF_8);
        // 4 integer fields + 1 boolean field + 1 int string length + string bytes
        return new ByteArrayBuilder(Integer.BYTES * 5 + 1 + txtBytes.length)
                .append(width)
                .append(height)
                .append(LuaObject.of(gpuUD).serialize(serialData, mappedObjs, additionalData))
                .append(isAlive)
                // TODO append fg color
                // TODO append bg color
                .append(txtBytes.length)
                .appendAll(txtBytes)
                .append(lStart)
                .toArray();
    }

    @LuaDeserializer
    public static TextBufferUD luaDeserialize(LuaObject[] objs, ByteArrayReader reader, Queue<Runnable> postActions, Object additionalData) {
        int width = reader.readInt();
        int height = reader.readInt();
        LuaObject gpuUDWrapper = objs[reader.readInt()];
        boolean isFreed = reader.readBool();
        char[] text = new String(reader.readArray(reader.readInt()), StandardCharsets.UTF_8).toCharArray();
        // TODO read fg color
        // TODO read bg color
        int lStart = reader.readInt();

        var nu = new TextBufferUD(width, height, null, isFreed, lStart);
        System.arraycopy(text, 0, nu.text, 0, text.length);

        // trigger update to this buffer
        ((LuaVirtualMachine) additionalData).dirtyBuffer(nu);

        // unwrap gpuUD later
        postActions.add(() -> nu.gpuUD = (GpuUD) gpuUDWrapper.refVal);
        return nu;
    }

    @Override
    public boolean luaFieldGuard(LuaObject key, LuaObject value) {
        return isAlive;
    }

    @Override
    public boolean luaCallGuard(String name, LuaObject[] arguments) {
        return isAlive;
    }

    public Set<ScreenBlockEntity> getAssociatedScreens() {
        Set<ScreenBlockEntity> screens = gpuUD.screenBufferMap.getBack(this);
        return screens == null ? Set.of() : screens;
    }

    public enum PasteMode {
        STOP(LineMode.SINGLE, false, false),
        STOP_CLEAR(LineMode.SINGLE, true, false),
        FILL_CLIP(LineMode.MULTI, false, false),
        FILL_CLIP_CLEAR(LineMode.MULTI, true, false),
        FILL_SPILL(LineMode.MULTI, false, true),
        FILL_SPILL_CLEAR(LineMode.MULTI, true, true),
        SCROLL_CLIP(LineMode.SCROLL, false, false),
        SCROLL_CLIP_CLEAR(LineMode.SCROLL, true, false),
        SCROLL_SPILL(LineMode.SCROLL, false, true),
        SCROLL_SPILL_CLEAR(LineMode.SCROLL, true, true),

        ;

        public final LineMode lineMode;
        public final boolean clearRestOnNewLine;
        public final boolean spillOnBufferLineEnd;

        PasteMode(LineMode lineMode, boolean clearRestOnNewLine, boolean spillOnBufferLineEnd) {
            this.lineMode = lineMode;
            this.clearRestOnNewLine = clearRestOnNewLine;
            this.spillOnBufferLineEnd = spillOnBufferLineEnd;
        }

        public enum LineMode {
            SINGLE, MULTI, SCROLL
        }
    }

    @Override
    public LuaObject getSelfAsLuaObject() {
        return luaSelf;
    }

    @Override
    public void setSelfAsLuaObject(LuaObject self) {
        luaSelf = self;
    }
}
