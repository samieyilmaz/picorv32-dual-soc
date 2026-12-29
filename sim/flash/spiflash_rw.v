/*
 *  PicoSoC - A simple example SoC using PicoRV32
 *
 *  Copyright (C) 2017  Claire Xenia Wolf <claire@yosyshq.com>
 *
 *  Permission to use, copy, modify, and/or distribute this software for any
 *  purpose with or without fee is hereby granted, provided that the above
 *  copyright notice and this permission notice appear in all copies.
 *
 *  THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
 *  WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
 *  MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
 *  ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
 *  WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
 *  ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
 *  OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.
 *
 */

`timescale 1 ns / 1 ps

//
// Writable SPI flash simulation model for the in-system programmer (ISP)
// bootloader.
//
// sim/vendor/spiflash.v (the upstream picosoc model) is read-only and is
// kept unmodified since it is still used by the plain boot/cache tests.
// This model exists so the ISP bootloader's erase/program path -- and the
// PC-side wire protocol built on top of it -- can be exercised in
// simulation against a flash that actually changes state.
//
// What it models: single-lane (standard) SPI mode 0 only, matching how
// rtl/vendor/spimemio.v talks to flash after reset (0xFF, then 0xAB, then
// 0x03 + 24-bit address with continuous sequential reads) and how the
// bootloader bitbangs it by hand at slow, irregular rates. Commands: FF,
// AB, B9, 9F, 05, 06, 04, 03, 02, 20, D8, C7. Status register bit layout and
// busy/write-enable-latch timing follow a generic Macronix-style part
// closely enough for the bootloader's polling loop to exercise real
// transitions.
//
// What it does NOT model: dual/quad/DDR SPI (BB/EB/ED and friends), OTP,
// security register, SFDP, or any command not listed above. Unknown
// commands and any command other than 05 issued while WIP is set are
// silently ignored, same as picking up the CS-low session and dropping it
// on the floor.
//
// Sampling/output timing mirrors sim/vendor/spiflash.v's mode_spi
// convention exactly: io0 (MOSI) is sampled on the rising clk edge, io1
// (MISO) is updated (with a #1 delay on the assign, same as the vendor
// model) once clk has gone low, so it is stable well before the next
// rising edge. This works whether the master is spimemio's clocked state
// machine or firmware bitbanging the SPI config register by hand.
//

module spiflash_rw #(
	parameter integer BUSY_POLLS = 3
) (
	input csb,
	input clk,
	inout io0, // MOSI
	inout io1, // MISO
	inout io2, // unused, always hi-z
	inout io3  // unused, always hi-z
);
	localparam verbose = 0;

	// 4 MB (32 Mb) flash, byte addressable. The name and shape are a
	// contract: testbenches poke it (and `bp` below) hierarchically.
	reg [7:0] memory [0:4*1024*1024-1];

	reg [3:0] bp = 0; // protect bits; settable hierarchically by a testbench

	// ---------------- device state ----------------

	reg powered_up = 0; // set by 0xAB, cleared by 0xB9
	reg WEL         = 0; // write-enable latch
	reg WIP         = 0; // write-in-progress

	wire [7:0] sr = {1'b0, 1'b0, bp, WEL, WIP};

	// Counts down the number of remaining "0x05 while busy" CS sessions
	// before WIP clears; see the busy-polling comment near the bottom of
	// spi_action.
	integer busy_countdown = 0;

	integer erase_count   = 0; // number of completed 20h/D8h erases
	integer program_bytes = 0; // number of bytes committed by 02h

	// ---------------- per-transaction state ----------------

	reg [7:0]  buffer   = 0; // shared shift-in / shift-out register
	integer    bitcount  = 0;
	integer    bytecount = 0;

	reg [7:0]  spi_cmd    = 0;
	reg [23:0] spi_addr   = 0;
	reg        cmd_wel    = 0; // WEL as sampled when the command byte landed
	reg        busy_reject = 0; // whole CS session is being ignored

	// ---------------- flash contents ----------------

	reg [1023:0] firmware_file;
	integer fw_i;
	initial begin
		for (fw_i = 0; fw_i < 4*1024*1024; fw_i = fw_i + 1)
			memory[fw_i] = 8'hFF;
		if ($value$plusargs("firmware=%s", firmware_file))
			$readmemh(firmware_file, memory);
	end

	// ---------------- pad drivers ----------------

	reg io1_oe   = 0;
	reg io1_dout = 0;

	// No "#1" on these assigns: Verilator rejects a delayed tristate
	// assign ("not in propagation graph"), and nothing here relies on the
	// 1 ns pad delay -- the bit timing is set by the SPI clock edges.
	assign io0 = 1'bz;                         // never driven (MOSI is an input)
	assign io1 = io1_oe ? io1_dout : 1'bz;      // MISO
	assign io2 = 1'bz;
	assign io3 = 1'bz;

	// ---------------- erase helper ----------------

	task do_erase;
		input [23:0] base_addr;
		input integer size;
		integer i;
		reg [21:0] base;
		begin
			base = base_addr[21:0] & ~(size - 1);
			for (i = 0; i < size; i = i + 1)
				memory[base + i] = 8'hFF;
		end
	endtask

	task do_erase_all;
		integer i;
		begin
			for (i = 0; i < 4*1024*1024; i = i + 1)
				memory[i] = 8'hFF;
		end
	endtask

	// ---------------- per-byte command handling ----------------
	//
	// Called once a full byte has been shifted in on io0. `buffer` holds
	// that byte at entry, and by the time this task returns it holds the
	// byte to shift out (MSB first) during the *next* byte's clocking --
	// the same combined shift-register trick sim/vendor/spiflash.v uses.

	task spi_action;
		begin
			if (bytecount == 1) begin
				spi_cmd  = buffer;
				cmd_wel  = WEL;
				busy_reject = (!powered_up && spi_cmd != 8'hAB) ||
				              (WIP && spi_cmd != 8'h05);
			end

			if (!busy_reject) begin
				if (spi_cmd == 8'hAB && bytecount == 1)
					powered_up = 1;

				if (spi_cmd == 8'hB9 && bytecount == 1)
					powered_up = 0;

				// RDID: C2 20 16 repeating (Macronix MX25L3233F).
				if (spi_cmd == 8'h9F) begin
					case ((bytecount - 1) % 3)
						0: buffer = 8'hC2;
						1: buffer = 8'h20;
						2: buffer = 8'h16;
					endcase
				end

				// RDSR: status register, repeating. The busy countdown
				// only advances once per CS session (guarded on
				// bytecount == 1) so a host that clocks out more than one
				// status byte per chip-select pulse still only consumes
				// one "poll" -- see the CS-rise comment for why the
				// decrement is offset by one from BUSY_POLLS.
				if (spi_cmd == 8'h05) begin
					buffer = sr;
					if (bytecount == 1 && WIP) begin
						if (busy_countdown == 0)
							WIP = 0;
						else
							busy_countdown = busy_countdown - 1;
					end
				end

				// READ: 3 address bytes, then continuous read with
				// address increment (no page wrap).
				if (spi_cmd == 8'h03) begin
					if (bytecount == 2) spi_addr[23:16] = buffer;
					if (bytecount == 3) spi_addr[15:8]  = buffer;
					if (bytecount == 4) spi_addr[7:0]   = buffer;
					if (bytecount >= 4) begin
						buffer   = memory[spi_addr[21:0]];
						spi_addr = spi_addr + 1'b1;
					end
				end

				// PAGE PROGRAM: 3 address bytes, then data bytes AND'd
				// into memory as they arrive, wrapping within the
				// 256-byte page. Only takes effect if WEL was set when
				// the command started (WIP == 0 is already guaranteed by
				// busy_reject above).
				if (spi_cmd == 8'h02) begin
					if (bytecount == 2) spi_addr[23:16] = buffer;
					if (bytecount == 3) spi_addr[15:8]  = buffer;
					if (bytecount == 4) spi_addr[7:0]   = buffer;
					if (bytecount >= 5 && cmd_wel) begin
						memory[spi_addr[21:0]] = memory[spi_addr[21:0]] & buffer;
						program_bytes = program_bytes + 1;
						spi_addr[7:0] = spi_addr[7:0] + 1'b1; // page wrap
					end
				end

				// SECTOR (20h, 4K) / BLOCK (D8h, 64K) ERASE: just latch
				// the address here; the erase itself happens on CS rise.
				if (spi_cmd == 8'h20 || spi_cmd == 8'hD8) begin
					if (bytecount == 2) spi_addr[23:16] = buffer;
					if (bytecount == 3) spi_addr[15:8]  = buffer;
					if (bytecount == 4) spi_addr[7:0]   = buffer;
				end
			end

			if (verbose) begin
				if (bytecount == 1)
					$write("<SPI-START>");
				$write("<SPI:%02x>", buffer);
			end
		end
	endtask

	// ---------------- CS edges ----------------

	always @(csb) begin
		if (csb) begin
			// Effects that land only once the command's CS session ends,
			// like a real part.
			if (!busy_reject) begin
				if (spi_cmd == 8'h06)
					WEL = 1;

				if (spi_cmd == 8'h04)
					WEL = 0;

				if (spi_cmd == 8'h02 && cmd_wel) begin
					WEL = 0;
					WIP = 1;
					busy_countdown = (BUSY_POLLS > 0) ? BUSY_POLLS - 1 : 0;
				end

				if ((spi_cmd == 8'h20 || spi_cmd == 8'hD8) && cmd_wel && bytecount >= 4) begin
					if (spi_cmd == 8'h20)
						do_erase(spi_addr, 4096);
					else
						do_erase(spi_addr, 65536);
					erase_count = erase_count + 1;
					WEL = 0;
					WIP = 1;
					busy_countdown = (BUSY_POLLS > 0) ? BUSY_POLLS - 1 : 0;
				end

				// CHIP ERASE (C7h): no address operand; wipes the whole
				// device on CS rise, same WEL/WIP handshake as above.
				if (spi_cmd == 8'hC7 && cmd_wel) begin
					do_erase_all;
					erase_count = erase_count + 1;
					WEL = 0;
					WIP = 1;
					busy_countdown = (BUSY_POLLS > 0) ? BUSY_POLLS - 1 : 0;
				end
			end

			if (verbose) begin
				$display("");
				$fflush;
			end

			// Forget the finished command, so a later CS pulse with no
			// clocks in it can't replay its CS-rise effects.
			spi_cmd     = 0;
			cmd_wel     = 0;
			busy_reject = 0;

			buffer    = 0;
			bitcount  = 0;
			bytecount = 0;
			io1_oe    = 0;
		end
	end

	// ---------------- clk edges ----------------

	// Sample MOSI on the rising edge.
	always @(posedge clk) begin
		if (!csb) begin
			buffer = {buffer[6:0], io0};
			bitcount = bitcount + 1;
			if (bitcount == 8) begin
				bitcount = 0;
				bytecount = bytecount + 1;
				spi_action;
			end
		end
	end

	// Drive MISO once clk has gone low, so it is valid well before the
	// next rising edge regardless of clock period -- works for spimemio's
	// fixed-rate clocking and for firmware bitbanging at slow, irregular
	// rates alike.
	always @(csb, clk) begin
		if (!csb && !clk) begin
			io1_oe   = 1;
			io1_dout = buffer[7];
		end
	end
endmodule
