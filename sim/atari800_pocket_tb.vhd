---------------------------------------------------------------------------
-- Testbench for atari800_pocket (mimics real APF stimulus)
--
-- 1. Streams a synthetic 16 KB "OS ROM" through the loader port while the
--    Atari is held in reset (exactly how APF data slots arrive), plus an
--    8 KB dummy BASIC. The synthetic OS is a 6502 loop:
--        C000: LDX #$00
--        C002: STX $D01A   ; GTIA COLBK (background colour)
--        C005: E8          ; INX
--        C006: JMP $C002
--    so the visible background colour cycles continuously -> proves reset
--    vector fetch (OS BRAM reads), RAM-less execution, hardware-register
--    writes, and gives every video frame a different, nonzero colour set.
-- 2. Releases reset, runs N frames.
-- 3. Verifies numerically (asserts, plus PPM dumps for inspection):
--    - output raster geometry: VS-to-VS = 456*262 clk_vid, 352 DE pixels
--      per line, 240 DE lines per frame
--    - capture alignment: reports the Atari line (after SOF) of the first
--      captured active line, to validate/tune V_PIC_TOP
--    - the picture is non-black and changes between consecutive frames
--    - genlock margin: the readout must start a captured row 1..7 lines
--      after the capture side finished it (8-line ring buffer)
-- 4. Stereo/PAL options (PAL_MODE, STEREO_MODE generics): the synthetic OS
--    first writes AUDC1 = $1F (volume-only, vol 15) to $D211, which is the
--    second POKEY when stereo is on and a mirror of the first one when off.
--    The audio check expects R /= L (stereo) or R = L, both loud (mono).
---------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;

entity atari800_pocket_tb is
generic (
    RUN_FRAMES : integer := 3;
    EMBEDDED_BOOT : integer := 0;  -- 1: skip loader streaming, boot the
                                   -- built-in AltirraOS/BASIC images
    DISK_FILE : string := "";      -- ATR/XEX image streamed into the disk
                                   -- slot + behavioral PSRAM before boot
    PAL_MODE : integer := 0;       -- 1: PAL machine (312 lines)
    STEREO_MODE : integer := 0     -- 1: second POKEY at $D210
);
end atari800_pocket_tb;

architecture sim of atari800_pocket_tb is
    constant TCLK : time := 34.858 ns;         -- 28.6875 MHz

    signal clk_core : std_logic := '0';
    signal clk_vid  : std_logic := '0';
    signal reset_n  : std_logic := '0';

    signal loader_en     : std_logic := '0';
    signal loader_region : std_logic_vector(1 downto 0) := "00";
    signal loader_addr   : std_logic_vector(16 downto 0) := (others => '0');
    signal loader_data   : std_logic_vector(7 downto 0) := (others => '0');

    signal video_r, video_g, video_b : std_logic_vector(7 downto 0);
    signal video_de, video_hs, video_vs : std_logic;
    signal audio_l, audio_r : std_logic_vector(15 downto 0);
    signal dbg_sof, dbg_blank : std_logic;

    -- disk port + behavioral 512 KB storage (16-bit words)
    signal disk_ld_en   : std_logic := '0';
    signal disk_ld_addr : std_logic_vector(22 downto 0) := (others => '0');
    signal disk_ld_data : std_logic_vector(15 downto 0) := (others => '0');
    signal disk_size    : std_logic_vector(23 downto 0) := (others => '0');
    signal disk_size_tog : std_logic := '0';
    signal st_req, st_we, st_ack : std_logic;
    signal st_addr  : std_logic_vector(21 downto 0);
    signal st_wdata, st_rdata : std_logic_vector(15 downto 0);
    signal st_be    : std_logic_vector(1 downto 0);
    signal disk_act : std_logic;
    signal disk_loaded : boolean := false;
    signal dbg_sio_cmd_ready, dbg_sio_tx_pulse : std_logic;
    signal dbg_sio_cmd_bytes : std_logic_vector(39 downto 0);
    signal dbg_sio_tx_data : std_logic_vector(7 downto 0);
    signal dbg_sio_mounted : std_logic_vector(3 downto 0);
    signal dbg_sio_lines : std_logic_vector(3 downto 0);
    signal dbg_mem_done, dbg_mem_write : std_logic;
    signal dbg_mem_addr  : std_logic_vector(24 downto 0);
    signal dbg_mem_rdata : std_logic_vector(31 downto 0);
    signal dbg_mem_wdata : std_logic_vector(7 downto 0);

    function hex(v : std_logic_vector) return string is
        constant tab : string(1 to 16) := "0123456789ABCDEF";
        constant n : integer := (v'length + 3) / 4;
        variable padded : std_logic_vector(n*4 - 1 downto 0) := (others => '0');
        variable s : string(1 to n);
    begin
        padded(v'length - 1 downto 0) := v;
        for i in 0 to n-1 loop
            s(n-i) := tab(to_integer(unsigned(padded(i*4+3 downto i*4))) + 1);
        end loop;
        return s;
    end function;

    signal done : boolean := false;

    signal pal_in, stereo_in : std_logic;
    -- capture side: Atari line (after SOF) of the first active pixel
    signal cap_first_line : integer := -1;
    -- expected output frame length in clk_vid cycles
    function lines_per_field return integer is
    begin
        if PAL_MODE = 1 then return 312; else return 262; end if;
    end function;
    constant VS_PERIOD : integer := 456 * lines_per_field;

    -- synthetic OS ROM byte generator
    function os_byte(i : integer) return std_logic_vector is
    begin
        case i is
            -- program at $C000 (OS offset 0)
            when 0      => return x"A2";  -- LDX #$00
            when 1      => return x"00";
            when 2      => return x"8E";  -- STX $D01A
            when 3      => return x"1A";
            when 4      => return x"D0";
            when 5      => return x"E8";  -- INX
            when 6      => return x"4C";  -- JMP $C002
            when 7      => return x"02";
            when 8      => return x"C0";
            -- RTI stub at $C010 for NMI/IRQ
            when 16     => return x"40";
            -- reset entry at $C020: AUDC1 = $1F on $D211, then the loop
            when 32     => return x"A9";  -- LDA #$1F
            when 33     => return x"1F";
            when 34     => return x"8D";  -- STA $D211
            when 35     => return x"11";
            when 36     => return x"D2";
            when 37     => return x"4C";  -- JMP $C000
            when 38     => return x"00";
            when 39     => return x"C0";
            -- vectors
            when 16378  => return x"10";  -- $FFFA NMI lo
            when 16379  => return x"C0";  -- $FFFB NMI hi
            when 16380  => return x"20";  -- $FFFC RESET lo
            when 16381  => return x"C0";  -- $FFFD RESET hi
            when 16382  => return x"10";  -- $FFFE IRQ lo
            when 16383  => return x"C0";  -- $FFFF IRQ hi
            when others => return x"EA";  -- NOP filler
        end case;
    end function;

begin
    pal_in    <= '1' when PAL_MODE = 1 else '0';
    stereo_in <= '1' when STEREO_MODE = 1 else '0';

    coreclk : process
    begin
        while not done loop
            clk_core <= '1'; wait for TCLK/2;
            clk_core <= '0'; wait for TCLK/2;
        end loop;
        wait;
    end process;

    -- clk_vid = clk_core/4, edge-aligned (same PLL on hardware)
    vidclk : process
    begin
        while not done loop
            clk_vid <= '1'; wait for 2*TCLK;
            clk_vid <= '0'; wait for 2*TCLK;
        end loop;
        wait;
    end process;

    dut : entity work.atari800_pocket
    generic map ( V_PIC_TOP => 20 )
    port map (
        clk_core => clk_core,
        clk_vid  => clk_vid,
        reset_n  => reset_n,

        loader_en     => loader_en,
        loader_region => loader_region,
        loader_addr   => loader_addr,
        loader_data   => loader_data,

        video_r  => video_r,
        video_g  => video_g,
        video_b  => video_b,
        video_de => video_de,
        video_hs => video_hs,
        video_vs => video_vs,

        audio_l => audio_l,
        audio_r => audio_r,

        joy1_n        => "11111",
        joy2_n        => "11111",
        consol_start  => '0',
        consol_select => '0',
        consol_option => '0',
        key_return    => '0',
        key_space     => '0',
        cart_detach   => '0',
        disk_detach   => '0',
        boot_basic    => '0',   -- ship default (suppressed automatically when
                                -- a disk is mounted with no cartridge)

        disk_ld_en    => disk_ld_en,
        disk_ld_addr  => disk_ld_addr,
        disk_ld_data  => disk_ld_data,
        cart_ld_en    => '0',
        cart_ld_addr  => (others => '0'),
        cart_ld_data  => (others => '0'),
        h_pos         => x"08",
        stereo        => stereo_in,
        pal           => pal_in,
        disk_size     => disk_size,
        disk_size_tog => disk_size_tog,
        st_req        => st_req,
        st_we         => st_we,
        st_addr       => st_addr,
        st_wdata      => st_wdata,
        st_be         => st_be,
        st_rdata      => st_rdata,
        st_ack        => st_ack,
        disk_act      => disk_act,

        dbg_sio_cmd_ready => dbg_sio_cmd_ready,
        dbg_sio_cmd_bytes => dbg_sio_cmd_bytes,
        dbg_sio_tx_pulse  => dbg_sio_tx_pulse,
        dbg_sio_tx_data   => dbg_sio_tx_data,
        dbg_sio_mounted   => dbg_sio_mounted,
        dbg_sio_lines     => dbg_sio_lines,

        dbg_sof       => dbg_sof,
        dbg_blank     => dbg_blank,
        dbg_mem_done  => dbg_mem_done,
        dbg_mem_addr  => dbg_mem_addr,
        dbg_mem_write => dbg_mem_write,
        dbg_mem_rdata => dbg_mem_rdata,
        dbg_mem_wdata => dbg_mem_wdata
    );

    -- memory transaction trace -> mem_trace.log (full boot, capped)
    memtrace : process
        variable n : integer := 0;
        variable l : line;
        file tf : text;
    begin
        wait until reset_n = '1';
        file_open(tf, "mem_trace.log", write_mode);
        while not done and n < 5000000 loop
            wait until rising_edge(clk_core);
            if dbg_mem_done = '1' then
                if dbg_mem_write = '1' then
                    write(l, "WR " & hex(dbg_mem_addr) & " " & hex(dbg_mem_wdata));
                else
                    write(l, "RD " & hex(dbg_mem_addr) & " " & hex(dbg_mem_rdata));
                end if;
                writeline(tf, l);
                n := n + 1;
            end if;
        end loop;
        file_close(tf);
        report "=== memtrace done (" & integer'image(n) & " transactions) ===";
        wait;
    end process;

    -- behavioral PSRAM: 512 KB, 3-cycle latency, honours byte enables
    storage : process(clk_core)
        type stmem_t is array (0 to 262143) of std_logic_vector(15 downto 0);
        variable mem : stmem_t;
        variable lat : integer := 0;
        variable w : std_logic_vector(15 downto 0);
    begin
        if rising_edge(clk_core) then
            st_ack <= '0';
            if st_req = '1' and st_ack = '0' then
                if lat < 3 then
                    lat := lat + 1;
                else
                    lat := 0;
                    if st_we = '1' then
                        w := mem(to_integer(unsigned(st_addr(17 downto 0))));
                        if st_be(0) = '1' then w(7 downto 0)  := st_wdata(7 downto 0);  end if;
                        if st_be(1) = '1' then w(15 downto 8) := st_wdata(15 downto 8); end if;
                        mem(to_integer(unsigned(st_addr(17 downto 0)))) := w;
                    else
                        st_rdata <= mem(to_integer(unsigned(st_addr(17 downto 0))));
                    end if;
                    st_ack <= '1';
                end if;
            end if;
        end if;
    end process;

    -- stream the disk image into the loader port (like the APF would)
    diskload : process
        type char_file is file of character;
        file f : char_file;
        variable c0, c1 : character;
        variable widx : integer := 0;
        variable nbytes : integer := 0;
        variable w : std_logic_vector(15 downto 0);
    begin
        if DISK_FILE'length = 0 then
            disk_loaded <= true;
            wait;
        end if;
        wait for 40*TCLK;
        file_open(f, DISK_FILE, read_mode);
        while not endfile(f) loop
            read(f, c0);
            nbytes := nbytes + 1;
            w(7 downto 0) := std_logic_vector(to_unsigned(character'pos(c0), 8));
            if not endfile(f) then
                read(f, c1);
                nbytes := nbytes + 1;
                w(15 downto 8) := std_logic_vector(to_unsigned(character'pos(c1), 8));
            else
                w(15 downto 8) := (others => '0');
            end if;
            wait until rising_edge(clk_core);
            disk_ld_en   <= '1';
            disk_ld_addr <= std_logic_vector(to_unsigned(widx, 23));
            disk_ld_data <= w;
            wait until rising_edge(clk_core);
            disk_ld_en <= '0';
            for k in 0 to 16 loop
                wait until rising_edge(clk_core);
            end loop;
            widx := widx + 1;
        end loop;
        file_close(f);
        -- publish the exact size (as core_top does from the datatable)
        disk_size <= std_logic_vector(to_unsigned(nbytes, 24));
        wait until rising_edge(clk_core);
        disk_size_tog <= not disk_size_tog;
        report "disk image streamed: " & integer'image(nbytes) & " bytes";
        disk_loaded <= true;
        wait;
    end process;

    -- SIO exchange monitor: command frames + every response byte
    siomon : process
        variable n_cmd, n_tx : integer := 0;
        variable ready_d : std_logic := '0';
    begin
        wait until reset_n = '1';
        report "SIO: mounted flags (mnt/xfd/xex/atr) = " &
               integer'image(to_integer(unsigned(dbg_sio_mounted)));
        while not done loop
            wait until rising_edge(clk_core);
            if dbg_sio_cmd_ready = '1' and ready_d = '0' and n_cmd < 40 then
                n_cmd := n_cmd + 1;
                report "SIO CMD: dev=" & hex(dbg_sio_cmd_bytes(7 downto 0)) &
                       " cmd=" & hex(dbg_sio_cmd_bytes(15 downto 8)) &
                       " aux=" & hex(dbg_sio_cmd_bytes(31 downto 16)) &
                       " ck="  & hex(dbg_sio_cmd_bytes(39 downto 32));
            end if;
            ready_d := dbg_sio_cmd_ready;
            if dbg_sio_tx_pulse = '1' and n_tx < 40 then
                n_tx := n_tx + 1;
                report "SIO TX: " & hex(dbg_sio_tx_data);
            end if;
        end loop;
        report "SIO totals: " & integer'image(n_cmd) & " cmds, " &
               integer'image(n_tx) & " tx bytes";
        wait;
    end process;

    -- pin-level monitor: command-line edges, TXD edges, 1.79 MHz tick liveness
    pinmon : process
        variable cmd_d, txd_d, rxd_d : std_logic := '1';
        variable n_cmd_edge, n_txd_edge, n_rxd_edge : integer := 0;
        variable e179_ticks : integer := 0;
        variable cyc : integer := 0;
    begin
        wait until reset_n = '1';
        while not done loop
            wait until rising_edge(clk_core);
            cyc := cyc + 1;
            if dbg_sio_lines(0) = '1' then
                e179_ticks := e179_ticks + 1;
            end if;
            if cyc = 2000000 then   -- ~70 ms in
                report "PIN: e179 ticks in first 2M cycles = " & integer'image(e179_ticks);
            end if;
            if dbg_sio_lines(1) /= rxd_d then
                n_rxd_edge := n_rxd_edge + 1;
                if n_rxd_edge <= 6 or (n_rxd_edge mod 100) = 0 then
                    report "PIN: RXD edge #" & integer'image(n_rxd_edge) &
                           " at cycle " & integer'image(cyc);
                end if;
            end if;
            rxd_d := dbg_sio_lines(1);
            if dbg_sio_lines(3) /= cmd_d and n_cmd_edge < 20 then
                n_cmd_edge := n_cmd_edge + 1;
                report "PIN: SIO_COMMAND -> " & std_logic'image(dbg_sio_lines(3)) &
                       " at cycle " & integer'image(cyc);
            end if;
            cmd_d := dbg_sio_lines(3);
            if dbg_sio_lines(2) /= txd_d then
                n_txd_edge := n_txd_edge + 1;
                if n_txd_edge <= 10 then
                    report "PIN: SIO_TXD edge #" & integer'image(n_txd_edge) &
                           " at cycle " & integer'image(cyc);
                end if;
            end if;
            txd_d := dbg_sio_lines(2);
        end loop;
        report "PIN totals: cmd edges=" & integer'image(n_cmd_edge) &
               " txd edges=" & integer'image(n_txd_edge) &
               " e179=" & integer'image(e179_ticks);
        wait;
    end process;

    -- disk activity monitor: counts served READ/WRITE commands
    actmon : process
        variable n : integer := 0;
    begin
        wait until reset_n = '1';
        while not done loop
            wait until rising_edge(clk_core);
            if disk_act = '1' then
                n := n + 1;
                if n <= 20 or (n mod 50) = 0 then
                    report "disk server: command #" & integer'image(n);
                end if;
                wait until disk_act = '0' or done;
            end if;
        end loop;
        report "disk server served " & integer'image(n) & " READ/WRITE commands";
        wait;
    end process;

    stim : process
    begin
        reset_n <= '0';
        wait for 20*TCLK;

        if EMBEDDED_BOOT = 1 then
            wait until disk_loaded;
            wait for 200*TCLK;
            report "=== releasing reset (embedded AltirraOS boot) ===";
            reset_n <= '1';
            wait until done;
            report "=== stimulus done ===";
            wait;
        end if;

        -- stream OS ROM (region 00), one byte every 4 clk_core like data_loader
        for i in 0 to 16383 loop
            wait until rising_edge(clk_core);
            loader_en     <= '1';
            loader_region <= "00";
            loader_addr   <= std_logic_vector(to_unsigned(i, 17));
            loader_data   <= os_byte(i);
            wait until rising_edge(clk_core);
            loader_en     <= '0';
            wait until rising_edge(clk_core);
            wait until rising_edge(clk_core);
        end loop;

        -- stream dummy BASIC (region 01), NOPs
        for i in 0 to 8191 loop
            wait until rising_edge(clk_core);
            loader_en     <= '1';
            loader_region <= "01";
            loader_addr   <= std_logic_vector(to_unsigned(i, 17));
            loader_data   <= x"EA";
            wait until rising_edge(clk_core);
            loader_en     <= '0';
            wait until rising_edge(clk_core);
            wait until rising_edge(clk_core);
        end loop;

        wait for 100*TCLK;
        report "=== releasing reset ===";
        reset_n <= '1';

        wait until done;
        report "=== stimulus done ===";
        wait;
    end process;

    -- capture-side alignment probe: count Atari lines from SOF to first DE
    probe : process
        variable clks_since_sof : integer := 0;
        variable reported : integer := 0;
    begin
        wait until reset_n = '1';
        while not done loop
            wait until rising_edge(clk_core);
            clks_since_sof := clks_since_sof + 1;
            if dbg_sof = '1' then
                clks_since_sof := 0;
            end if;
            if dbg_blank = '0' and clks_since_sof > 100 and reported < 3 then
                cap_first_line <= clks_since_sof / 1824;
                report "first active pixel at line " &
                    integer'image(clks_since_sof / 1824) &
                    " (+" & integer'image(clks_since_sof mod 1824) & " clks) after SOF";
                reported := reported + 1;
                -- wait for next field before reporting again
                wait until dbg_sof = '1' or done;
                clks_since_sof := 0;
            end if;
        end loop;
        wait;
    end process;

    -- output raster checker + PPM dumps
    check : process
        variable vs_last   : integer := -1;
        variable clk_count : integer := 0;
        variable de_in_line : integer := 0;
        variable de_lines   : integer := 0;
        variable frame_no   : integer := 0;
        variable l : line;
        file ppm : text;
        variable ppm_open : boolean := false;
        variable frame_sum : integer := 0;
        variable prev_sum  : integer := -1;
        variable out_first_line : integer := -1;
        variable margin : integer;
    begin
        wait until reset_n = '1';
        loop
            wait until rising_edge(clk_vid);
            clk_count := clk_count + 1;

            if video_de = '1' then
                if out_first_line < 0 and vs_last >= 0 then
                    out_first_line := (clk_count - vs_last) / 456;
                end if;
                de_in_line := de_in_line + 1;
                if ppm_open then
                    write(l, integer'image(to_integer(unsigned(video_r))) & " " &
                             integer'image(to_integer(unsigned(video_g))) & " " &
                             integer'image(to_integer(unsigned(video_b))) & " ");
                    writeline(ppm, l);
                end if;
                frame_sum := frame_sum + to_integer(unsigned(video_r))
                                       + to_integer(unsigned(video_g))
                                       + to_integer(unsigned(video_b));
            end if;
            if video_hs = '1' then
                if de_in_line /= 0 then
                    assert de_in_line = 352
                        report "DE pixels per line = " & integer'image(de_in_line) & " (want 352)"
                        severity warning;
                    de_lines := de_lines + 1;
                end if;
                de_in_line := 0;
            end if;

            if video_vs = '1' then
                if vs_last >= 0 then
                    margin := out_first_line - cap_first_line;
                    report "frame " & integer'image(frame_no) &
                        ": VS-to-VS = " & integer'image(clk_count - vs_last) &
                        " clks (want " & integer'image(VS_PERIOD) & " = 456*" &
                        integer'image(lines_per_field) & "), DE lines = " &
                        integer'image(de_lines) &
                        ", first DE line = " & integer'image(out_first_line) &
                        " (capture " & integer'image(cap_first_line) &
                        ", margin " & integer'image(margin) & ")" &
                        ", frame pixel sum = " & integer'image(frame_sum);
                    if frame_no >= 1 then
                        assert clk_count - vs_last = VS_PERIOD
                            report "CHECK FAILED: VS-to-VS is not 456 x lines per field"
                            severity error;
                        assert de_lines = 240
                            report "CHECK FAILED: DE lines per frame /= 240"
                            severity error;
                        assert margin >= 1 and margin <= 7
                            report "CHECK FAILED: readout/capture margin outside 1..7 lines"
                            severity error;
                        assert frame_sum > 0
                            report "frame is all black!" severity error;
                        assert frame_sum /= prev_sum
                            report "frame identical to previous (colour not cycling?)"
                            severity warning;
                    end if;
                    prev_sum := frame_sum;
                    if ppm_open then
                        file_close(ppm);
                        ppm_open := false;
                        report "wrote frame" & integer'image(frame_no) & ".ppm";
                    end if;
                    frame_no := frame_no + 1;
                    if frame_no >= RUN_FRAMES then
                        done <= true;
                        wait;
                    end if;
                    -- dump only the last two frames (PPM writes are slow)
                    if frame_no >= RUN_FRAMES-2 and not ppm_open then
                        file_open(ppm, "frame" & integer'image(frame_no) & ".ppm", write_mode);
                        write(l, string'("P3")); writeline(ppm, l);
                        write(l, string'("352 240")); writeline(ppm, l);
                        write(l, string'("255")); writeline(ppm, l);
                        ppm_open := true;
                    end if;
                end if;
                vs_last := clk_count;
                de_lines := 0;
                frame_sum := 0;
                out_first_line := -1;
            end if;
        end loop;
    end process;

    -- audio: compare L/R once the stereo prologue has run (after frame 1)
    audio_check : process
        variable n, n_diff, n_x : integer := 0;
        variable l_min, r_min : integer := 65535;
        variable l_max, r_max : integer := -65536;
        variable lv, rv : integer;
    begin
        wait until reset_n = '1';
        wait for 20 ms;   -- > 1 field; the prologue runs right after reset
        while not done loop
            wait until rising_edge(clk_core) or done;
            exit when done;
            if Is_X(audio_l) or Is_X(audio_r) then n_x := n_x + 1; end if;
            lv := to_integer(signed(audio_l));
            rv := to_integer(signed(audio_r));
            if lv < l_min then l_min := lv; end if;
            if lv > l_max then l_max := lv; end if;
            if rv < r_min then r_min := rv; end if;
            if rv > r_max then r_max := rv; end if;
            if lv /= rv then n_diff := n_diff + 1; end if;
            n := n + 1;
        end loop;
        report "audio: L " & integer'image(l_min) & ".." & integer'image(l_max) &
               ", R " & integer'image(r_min) & ".." & integer'image(r_max) &
               ", samples with L/=R: " & integer'image(n_diff) & " of " &
               integer'image(n) & ", undefined (X/U): " & integer'image(n_x);
        if n > 0 and EMBEDDED_BOOT = 0 then
            if STEREO_MODE = 1 then
                assert n_diff > 0
                    report "CHECK FAILED: stereo on but L = R" severity error;
            else
                assert n_diff = 0
                    report "CHECK FAILED: stereo off but L /= R" severity error;
            end if;
        end if;
        wait;
    end process;

end sim;
