`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Company: ITEP
// Engineer: SvirLex
// 
// Create Date:    00:52:30 11/06/2025 
// Design Name:    UWFD64 
// Module Name:    ethernet 
// Project Name:   mainfpga
// Target Devices: XC6SLX45T
// Tool versions: 
// Description:    Wrapper for ethernet MAC
// Module do all the ethernet communication and send commands to top:
// Commands (cmd):
// 0 - none
// 1 - read sdram data (<value> 32-bit words from the address <address>)
// 2 - read register at <address>
// 3 - write register at <address> with <value>
// 4-7 - reserved
// Dependencies: 
//
// Revision: 
// Revision 0.01 - File Created
// Additional Comments: 
//	We process a few types of packets
//	Receive: ARP, PING, UDP and answer for these protocols
//	UDP data recaived - our commands:
// 32-bit word:
// 0 - command (1 - read SDRAM, 2 - read register, 3 - write register)
// 1 - address
// 2 - value for register write or length for SDRAM read. Long reads are divided not to 
// overflow ethernet packet maximum. We don't send splitted UDP packets
//	UDP replies:
// 0 - repeat the command, Set bit 31 if error
// 1 - repeat the address
// 2 - read SDRAM : repeat the length
//     read register : the value read
//     write register : repeat the value
//     error : error code (1 - unknown command ...)
// 3.. SDRAM data. No data for wrong address or other error
//////////////////////////////////////////////////////////////////////////////////
module ethernet(
	// general
	input clk125,		// system clock
	input clk125_90,	// system clock phase + 90
	input reset,		// system reset
	output error,		// ethernet error
	output reg rcvcnt,	// pulse receiver counter
	output reg trcnt,	// pulse transmitter counter
	output [4:0] debug,	// debug lines
	output [13:0] mac_status,	// mac_status for debugging
	input [47:0] MAC,	// Our MAC
	input [31:0] IP,	// Our IP
	input [15:0] PORT,	// Out listen UDP port
	// interface to SDRAM
	output reg [31:0] address,	// SDRAM or register address
	output reg [31:0] value,	// value for register write
	input [31:0] reg_data,		// register read value
	input [31:0] data,		// SDRAM read data
	input dvalid,			// SDRAM data valid
	output reg reg_write = 0,	// pulse to write register
	output reg sdram_read = 0,	// pulse to read one word from SDRAM
	output reg new_udp_read = 0,	// pulse to invalidate SDRAM FIFO on new UDP read
	// PHY interface
	input rgmii_rx_clk,
	input [3:0] rgmii_rxd,
	input rgmii_rx_ctl,
	output rgmii_tx_clk,
	output [3:0] rgmii_txd,
	output rgmii_tx_ctl,
	output mac_gmii_tx_en
	);

	function [16:0] IPCHECKSUM;	// addition for IP checksum calculation
	input [15:0] termA;
	input [15:0] termB;
	begin
		IPCHECKSUM = termA + termB;
		if (IPCHECKSUM[16]) IPCHECKSUM = IPCHECKSUM + 1;
	end
	endfunction

	reg [7:0] tdata = 0;
	reg tvalid = 0;
	wire tready;
	reg tlast = 0;
	wire tuser;
	wire [7:0] rdata;
	wire rvalid;
	reg rready = 1;
	wire rlast;
	wire ruser;
	
	localparam IPG_GAP = 8'd12;
	localparam UDP_PORT = 16'd6629;	// not nessesary, but...
	localparam UDP_MAX_DATA = 1024;	// could be upto 1500 (MTU) - 20 (IP header) - 8 (UDP header) - 12 (our header) = 1460
	localparam DUMMY_DELAY = 32;	// It shouldn't be, but we need it
	
	localparam [3:0] 
		STATE_IDLE = 4'h0,
		STATE_RECEIVE = 4'h1,
		STATE_ARP = 4'h2,
		STATE_PING = 4'h3,
		STATE_RREG = 4'h4,
		STATE_WREG = 4'h5,
		STATE_SDRAM = 4'h6,
		STATE_ERROR = 4'h7,
		STATE_HEADER = 4'h8,
		STATE_DELAY = 4'h9,
		STATE_FILLCOPY = 4'hA,
		STATE_IPHEADER = 4'hB,
		STATE_IPSENDHDR = 4'hC,
		STATE_PINGCSUM = 4'hD,
		STATE_UDPHEADER = 4'hE,
		STATE_SDRAMDATA = 4'hF;
		
	reg [3:0] state;
	reg [3:0] next_state;
	reg rcv_error;
	localparam MAXRCV = 128;
	reg [7:0] rcv_buf [MAXRCV-1:0];
	reg [10:0] rcv_byte_cnt;
	reg [10:0] snd_byte_cnt;
	reg [15:0] ip_byte_len;
	reg [15:0] sdram_len;
	reg [15:0] sdram_cnt;
	reg sdram_wait = 0;
	reg [31:0] sdram_data;
	reg [31:0] sdram_data_copy;
	reg [15:0] ip_header_buf [9:0];
	reg [16:0] ip_check_sum;
	reg [15:0] IP_IDcnt = 0;
	reg [31:0] sdram_send_cnt = 0;
	reg [31:0] sdram_next_cnt = 0;
	reg new_udp = 0;
	reg [15:0] udp_length = 0;
	wire [47:0] src_MAC;
	wire [47:0] dst_MAC;
	wire [31:0] src_IP;
	wire [31:0] dst_IP;	
	localparam [15:0]
		ETH_TYPE_IP = 16'h0800,
		ETH_TYPE_ARP = 16'h0806;
	wire [15:0] Eth_type;
	wire [15:0] IP_length;
	localparam [7:0]
		IP_TYPE_ICMP = 8'd1,
		IP_TYPE_UDP = 8'd17;
	wire [7:0]  IP_protocol;
	wire [15:0] src_port;
	wire [15:0] dst_port;
	localparam [31:0] 
		CMD_READ_SDRAM = 32'd1,
		CMD_READ_REG = 32'd2,
		CMD_WRITE_REG = 32'd3;
	wire [31:0] CMD_cmd;
	wire [31:0] CMD_adr;
	wire [31:0] CMD_len;
	localparam [15:0]
		ARP_OP_RQST = 16'd1,
		ARP_OP_RPLY = 16'd2;
	wire [15:0] ARP_op;
	wire [47:0] ARP_SHA;	// sender MAC
	wire [31:0] ARP_SIP;	// sender IP
	wire [31:0] ARP_TIP;	// target IP
	localparam [7:0] 
		ICMP_TYPE_REPLY = 8'd0,
		ICMP_TYPE_REQUEST = 8'd8;
	wire [7:0]  ICMP_type;
	localparam ICMP_PING_CODE = 0;
	wire [7:0]  ICMP_code;
	reg [31:0] delaycnt = 0;
	
	assign error = rcv_error;
	assign txready = 1;
	assign tuser = 0;
	assign debug[0] = tvalid;
	assign debug[4:1] = state;
	assign mac_status[13:10] = state;
//	Data in received block
	// Level 2 frame header
	//	Receive dst_MAC, MSB first
	assign dst_MAC[47:40] = rcv_buf[0]; 
	assign dst_MAC[39:32] = rcv_buf[1]; 
	assign dst_MAC[31:24] = rcv_buf[2]; 
	assign dst_MAC[23:16] = rcv_buf[3]; 
	assign dst_MAC[15:8]  = rcv_buf[4]; 
	assign dst_MAC[7:0]   = rcv_buf[5]; 
	//	Receive src_MAC, MSB first
	assign src_MAC[47:40] = rcv_buf[6]; 
	assign src_MAC[39:32] = rcv_buf[7]; 
	assign src_MAC[31:24] = rcv_buf[8]; 
	assign src_MAC[23:16] = rcv_buf[9]; 
	assign src_MAC[15:8]  = rcv_buf[10]; 
	assign src_MAC[7:0]   = rcv_buf[11];  
	//	Receive Ethernet type
	assign Eth_type[15:8] = rcv_buf[12]; 
	assign Eth_type[7:0]  = rcv_buf[13]; 
	//	IP header - we ignore most bytes so far including check sum
	assign IP_length[15:8] = rcv_buf[16];
	assign IP_length[7:0] = rcv_buf[17];
	assign IP_protocol    = rcv_buf[23]; 
	assign src_IP[31:24]  = rcv_buf[26]; 
	assign src_IP[23:16]  = rcv_buf[27]; 
	assign src_IP[15:8]   = rcv_buf[28]; 
	assign src_IP[7:0]    = rcv_buf[29]; 
	assign dst_IP[31:24]  = rcv_buf[30]; 
	assign dst_IP[23:16]  = rcv_buf[31]; 
	assign dst_IP[15:8]   = rcv_buf[32]; 
	assign dst_IP[7:0]    = rcv_buf[33]; 
	//	UDP header
	assign src_port[15:8] = rcv_buf[34]; 
	assign src_port[7:0]  = rcv_buf[35]; 
	assign dst_port[15:8] = rcv_buf[36]; 
	assign dst_port[7:0]  = rcv_buf[37]; 
	//	UDP data: our command
	assign CMD_cmd[31:24] = rcv_buf[42]; 
	assign CMD_cmd[23:16] = rcv_buf[43]; 
	assign CMD_cmd[15:8]  = rcv_buf[44]; 
	assign CMD_cmd[7:0]   = rcv_buf[45]; 
	assign CMD_adr[31:24] = rcv_buf[46]; 
	assign CMD_adr[23:16] = rcv_buf[47]; 
	assign CMD_adr[15:8]  = rcv_buf[48]; 
	assign CMD_adr[7:0]   = rcv_buf[49]; 
	assign CMD_len[31:24] = rcv_buf[50]; 
	assign CMD_len[23:16] = rcv_buf[51]; 
	assign CMD_len[15:8]  = rcv_buf[52]; 
	assign CMD_len[7:0]   = rcv_buf[53]; 
	//	ARP header
	assign ARP_op[15:8]   = rcv_buf[20]; 
	assign ARP_op[7:0]    = rcv_buf[21]; 
	assign ARP_SHA[47:40] = rcv_buf[22]; 
	assign ARP_SHA[39:32] = rcv_buf[23]; 
	assign ARP_SHA[31:24] = rcv_buf[24]; 
	assign ARP_SHA[23:16] = rcv_buf[25]; 
	assign ARP_SHA[15:8]  = rcv_buf[26]; 
	assign ARP_SHA[7:0]   = rcv_buf[27]; 
	assign ARP_SIP[31:24] = rcv_buf[28]; 
	assign ARP_SIP[23:16] = rcv_buf[29]; 
	assign ARP_SIP[15:8]  = rcv_buf[30]; 
	assign ARP_SIP[7:0]   = rcv_buf[31]; 
	assign ARP_TIP[31:24] = rcv_buf[38]; 
	assign ARP_TIP[23:16] = rcv_buf[39]; 
	assign ARP_TIP[15:8]  = rcv_buf[40]; 
	assign ARP_TIP[7:0]   = rcv_buf[41]; 
	//	ICMP - we support ping only
	assign ICMP_type      = rcv_buf[34];
	assign ICMP_code      = rcv_buf[35];

	always @(posedge clk125) begin
		// default values
		tvalid <= 0;
		tlast <= 0;
		reg_write <= 0;
		sdram_read <= 0;
		new_udp_read <= 0;
		
		if (reset) begin 
			state <= STATE_IDLE;
			new_udp <= 0;
		end else case (state)
			STATE_IDLE: begin	// Wait for request
				rcv_byte_cnt <= 0;
				rcv_error <= 0;
				rready <= 1;
				sdram_wait <= 0;
				if (rvalid) begin	// We expect here the first byte of Layer 2 frame
					rcv_buf[0] <= rdata;
					state <= STATE_RECEIVE;
					rcv_byte_cnt <= 1;
					if (ruser) rcv_error <= 1;
				end
			end
			STATE_RECEIVE: begin
				if (ruser) rcv_error <= 1;
				if (rcv_byte_cnt < MAXRCV) rcv_buf[rcv_byte_cnt] <= rdata;
				rcv_byte_cnt <= rcv_byte_cnt + 1;
				if (rlast) begin
					if (rcv_error) begin
						state <= STATE_IDLE;
					end else if (Eth_type == ETH_TYPE_IP && 
						dst_MAC == MAC && dst_IP == IP &&
						IP_protocol == IP_TYPE_ICMP && 
						ICMP_type == ICMP_TYPE_REQUEST && 
						ICMP_code == ICMP_PING_CODE) begin
						state <= STATE_IPHEADER;
						next_state <= STATE_PING;
						snd_byte_cnt <= 0;
						rready <= 0;
						ip_byte_len <= (IP_length > MAXRCV-14) ? MAXRCV-14 : IP_length;
					end else if (Eth_type == ETH_TYPE_IP && 
						dst_MAC == MAC && dst_IP == IP &&
						IP_protocol == IP_TYPE_UDP) begin
							case (CMD_cmd) 
							CMD_READ_SDRAM: begin
								if (CMD_len == 0) begin
									ip_byte_len <= 40;	// 20(IP_HEAD) + 8(UDP_HEAD) + 12(RESPONSE)
									udp_length <= 20;
									next_state <= STATE_ERROR;	// nothing to do
								end else begin
									sdram_send_cnt <= 0;
									new_udp <= 1;
									if (CMD_len > UDP_MAX_DATA) begin
										ip_byte_len <= UDP_MAX_DATA + 40;
										udp_length <= UDP_MAX_DATA + 20;
										sdram_len <= UDP_MAX_DATA;
									end else begin
										ip_byte_len <= CMD_len + 40;
										udp_length <= CMD_len + 20;										
										sdram_len <= CMD_len;
									end
									next_state <= STATE_SDRAM;
								end
							end
							CMD_READ_REG: begin
								ip_byte_len <= 40;	// 20(IP_HEAD) + 8(UDP_HEAD) + 12(RESPONSE)
								udp_length <= 20;
								next_state <= STATE_RREG;
							end
							CMD_WRITE_REG: begin
								ip_byte_len <= 40;	// 20(IP_HEAD) + 8(UDP_HEAD) + 12(RESPONSE)
								udp_length <= 20;
								next_state <= STATE_WREG;
								value <= CMD_len;
								reg_write <= 1;
							end
							default: begin 
								ip_byte_len <= 40;	// 20(IP_HEAD) + 8(UDP_HEAD) + 12(RESPONSE)
								udp_length <= 20;
								next_state <= STATE_ERROR;
							end
						endcase
						address <= CMD_adr;
						state <= STATE_IPHEADER;
						snd_byte_cnt <= 0;
						rready <= 0;
					end else if (Eth_type == ETH_TYPE_ARP &&
						ARP_op == ARP_OP_RQST && ARP_TIP == IP) begin
						state <= STATE_HEADER;
						next_state <= STATE_ARP;
						rready <= 0;
						snd_byte_cnt <= 0;
					end else begin
						state <= STATE_IDLE;
					end
				end
			end
			STATE_ARP: begin
				case (snd_byte_cnt)
				14 : tdata <= 0; //	Hardware type (1 - ethernet)
				15 : tdata <= 1;
				16 : tdata <= 8; // 	Protocal type (0x0800 - IPv4)
				17 : tdata <= 0;
				18 : tdata <= 6; //	Hardware (MAC) length
				19 : tdata <= 4; //	Protocol (IPv4) length
				20 : tdata <= ARP_OP_RPLY[15:8];
				21 : tdata <= ARP_OP_RPLY[7:0];
				22 : tdata <= MAC[47:40];
				23 : tdata <= MAC[39:32];
				24 : tdata <= MAC[31:24];
				25 : tdata <= MAC[23:16];
				26 : tdata <= MAC[15:8];
				27 : tdata <= MAC[7:0];
				28 : tdata <= IP[31:24];
				29 : tdata <= IP[23:16];
				30 : tdata <= IP[15:8];
				31 : tdata <= IP[7:0];
				32 : tdata <= src_MAC[47:40];
				33 : tdata <= src_MAC[39:32];
				34 : tdata <= src_MAC[31:24];
				35 : tdata <= src_MAC[23:16];
				36 : tdata <= src_MAC[15:8];
				37 : tdata <= src_MAC[7:0];
				38 : tdata <= ARP_SIP[31:24];
				39 : tdata <= ARP_SIP[23:16];
				40 : tdata <= ARP_SIP[15:8];
				41 : begin
					tdata <= ARP_SIP[7:0];
					state <= STATE_IDLE;
					tlast <= 1;
				end
				endcase
				if (tready) begin
					tvalid <= 1;
					snd_byte_cnt <= snd_byte_cnt + 1;
				end
			end
			STATE_PING: begin
				case (snd_byte_cnt)
				34 : tdata <= ICMP_TYPE_REPLY;
				35 : tdata <= ICMP_PING_CODE;
				36 : tdata <= ip_check_sum[15:8];	// Check sum
				37 : begin
					tdata <= ip_check_sum[7:0];	// Check sum
					state <= STATE_FILLCOPY;
				end
				endcase
				if (tready) begin
					tvalid <= 1;
					snd_byte_cnt <= snd_byte_cnt + 1;
				end
			end
			STATE_SDRAM: begin
				case (snd_byte_cnt)
				42 : begin 
					tdata <= CMD_cmd[31:24];	// repeat cmd
					if (!sdram_wait) begin
						sdram_read <= 1;		// read the first block word from sdram
						sdram_wait <= 1;
						if (new_udp) begin
							new_udp_read <= 1;
							new_udp <= 0;
						end
					end
				end
				43 : tdata <= CMD_cmd[23:16];
				44 : tdata <= CMD_cmd[15:8];
				45 : tdata <= CMD_cmd[7:0];
				46 : tdata <= address[31:24];	// actual address
				47 : tdata <= address[23:16];
				48 : tdata <= address[15:8];
				49 : tdata <= address[7:0];
				50 : tdata <= 0;	// actual length
				51 : tdata <= 0;
				52 : tdata <= sdram_len[15:8];
				53 : begin
					tdata <= sdram_len[7:0];
					state <= STATE_SDRAMDATA;
					sdram_cnt <= 0;
				end
				endcase
				if (tready) begin
					tvalid <= 1;
					snd_byte_cnt <= snd_byte_cnt + 1;
				end

			end
			STATE_RREG: begin
				case (snd_byte_cnt)
				42 : tdata <= CMD_cmd[31:24];	// repeat cmd
				43 : tdata <= CMD_cmd[23:16];
				44 : tdata <= CMD_cmd[15:8];
				45 : tdata <= CMD_cmd[7:0];
				46 : tdata <= CMD_adr[31:24];	// repeat addr
				47 : tdata <= CMD_adr[23:16];
				48 : tdata <= CMD_adr[15:8];
				49 : tdata <= CMD_adr[7:0];
				50 : tdata <= reg_data[31:24];	// read result itself
				51 : tdata <= reg_data[23:16];
				52 : tdata <= reg_data[15:8];
				53 : begin
					tdata <= reg_data[7:0];
					state <= STATE_IDLE;
					tlast <= 1;
				end
				endcase
				if (tready) begin
					tvalid <= 1;
					snd_byte_cnt <= snd_byte_cnt + 1;
				end
			end
			STATE_WREG: begin
				case (snd_byte_cnt)
				42 : tdata <= CMD_cmd[31:24];	// repeat cmd
				43 : tdata <= CMD_cmd[23:16];
				44 : tdata <= CMD_cmd[15:8];
				45 : tdata <= CMD_cmd[7:0];
				46 : tdata <= CMD_adr[31:24];	// repeat addr
				47 : tdata <= CMD_adr[23:16];
				48 : tdata <= CMD_adr[15:8];
				49 : tdata <= CMD_adr[7:0];
				50 : tdata <= CMD_len[31:24];	// data copy
				51 : tdata <= CMD_len[23:16];
				52 : tdata <= CMD_len[15:8];
				53 : begin
					tdata <= CMD_len[7:0];
					state <= STATE_IDLE;
					tlast <= 1;
				end
				endcase
				if (tready) begin
					tvalid <= 1;
					snd_byte_cnt <= snd_byte_cnt + 1;
				end
			end
			STATE_ERROR: begin
				case (snd_byte_cnt)
				42 : tdata <= CMD_cmd[31:24] | 8'h80;	// repeat cmd with error bit set
				43 : tdata <= CMD_cmd[23:16];
				44 : tdata <= CMD_cmd[15:8];
				45 : tdata <= CMD_cmd[7:0];
				46 : tdata <= CMD_adr[31:24];	// repeat addr
				47 : tdata <= CMD_adr[23:16];
				48 : tdata <= CMD_adr[15:8];
				49 : tdata <= CMD_adr[7:0];
				50 : tdata <= 0;		// error code
				51 : tdata <= 0;
				52 : tdata <= 0;
				53 : begin
					tdata <= 8'd1;
					state <= STATE_IDLE;
					tlast <= 1;
				end
				endcase
				if (tready) begin
					tvalid <= 1;
					snd_byte_cnt <= snd_byte_cnt + 1;
				end
			end
			STATE_HEADER: begin
				case (snd_byte_cnt) 
				//	destination: source of the received packet
				0  : tdata <= src_MAC[47:40];
				1  : tdata <= src_MAC[39:32];
				2  : tdata <= src_MAC[31:24];
				3  : tdata <= src_MAC[23:16];
				4  : tdata <= src_MAC[15:8];
				5  : tdata <= src_MAC[7:0];
				//	source: always our MAC
				6  : tdata <= MAC[47:40];
				7  : tdata <= MAC[39:32];
				8  : tdata <= MAC[31:24];
				9  : tdata <= MAC[23:16];
				10 : tdata <= MAC[15:8];
				11 : tdata <= MAC[7:0];
				12 : begin 
					if (next_state == STATE_ARP) begin
						tdata <= ETH_TYPE_ARP[15:8];
					end else begin
						tdata <= ETH_TYPE_IP[15:8];
					end
				end
				13 : begin 
					if (next_state == STATE_ARP) begin
						tdata <= ETH_TYPE_ARP[7:0];
						state <= STATE_ARP;
					end else begin
						tdata <= ETH_TYPE_IP[7:0];
						state <= STATE_IPSENDHDR;
					end
				end
				endcase	
				if (tready) begin
					tvalid <= 1;
					snd_byte_cnt <= snd_byte_cnt + 1;
				end
			end
			STATE_DELAY: begin
				if (delaycnt == 0) begin
					state <= STATE_IPHEADER;
				end else begin
					delaycnt <= delaycnt - 1;
				end
			end
			STATE_FILLCOPY: begin
				if (snd_byte_cnt == ip_byte_len + 13) begin	// PING response - send copy of received packet
					state <= STATE_IDLE;
					tlast <= 1;
				end
				tdata <= rcv_buf[snd_byte_cnt];
				if (tready) begin
					tvalid <= 1;
					snd_byte_cnt <= snd_byte_cnt + 1;
				end
			end
			STATE_IPHEADER: begin	// make IP header including checksum
				if (snd_byte_cnt == 0) begin	// we will use it here not to produce more counters
					ip_header_buf[0] <= 16'h4500;		// Version = 4, header length = 5, DSCP, ECN
					ip_header_buf[1] <= ip_byte_len;	// packet length
					ip_header_buf[2] <= IP_IDcnt;		// ID
					IP_IDcnt <= IP_IDcnt + 1;
					ip_header_buf[3] <= 0;			// Offset & flags
					ip_header_buf[4][15:8] <= 8'h40;	// TTL
					if (next_state == STATE_PING) begin
						ip_header_buf[4][7:0] <= IP_TYPE_ICMP;	
					end else begin
						ip_header_buf[4][7:0] <= IP_TYPE_UDP;	
					end
					ip_header_buf[5] <= 0;			// future place for the checksum
					ip_header_buf[6] <= IP[31:16];
					ip_header_buf[7] <= IP[15:0];
					ip_header_buf[8] <= src_IP[31:16];
					ip_header_buf[9] <= src_IP[15:0];
					ip_check_sum <= 0;
					snd_byte_cnt <= snd_byte_cnt + 1;
				end else if (snd_byte_cnt < 11) begin
					ip_check_sum <= IPCHECKSUM(ip_check_sum[15:0], ip_header_buf[snd_byte_cnt - 1]);
					snd_byte_cnt <= snd_byte_cnt + 1;
				end else begin
					ip_header_buf[5] <= 16'hFFFF - ip_check_sum[15:0];
					snd_byte_cnt <= 0;
					if (next_state == STATE_PING) begin
						state <= STATE_PINGCSUM;
					end else begin
						state <= STATE_HEADER;
					end
				end
			end
			STATE_IPSENDHDR: begin	// send IP header - just 5 32-bit words
				if (snd_byte_cnt == 33) begin
					if (next_state == STATE_PING) begin
						state <= STATE_PING;
					end else begin
						state <= STATE_UDPHEADER;
					end
				end
				tdata <= (snd_byte_cnt[0]) ? ip_header_buf[(snd_byte_cnt - 14)/2][7:0] : ip_header_buf[(snd_byte_cnt - 14)/2][15:8];
				if (tready) begin
					tvalid <= 1;
					snd_byte_cnt <= snd_byte_cnt + 1;
				end
			end
			STATE_PINGCSUM: begin	// calculate control sum for PING packet
				if (snd_byte_cnt == 0) begin	// we will use it here not to produce more counters
					ip_check_sum <= {1'b0, ICMP_TYPE_REPLY, ICMP_PING_CODE};
					snd_byte_cnt <= 2;
				end else if (snd_byte_cnt < (ip_byte_len - 20) / 2) begin
					ip_check_sum <= IPCHECKSUM(ip_check_sum[15:0], {rcv_buf[2*snd_byte_cnt+34], rcv_buf[2*snd_byte_cnt+35]});
					snd_byte_cnt <= snd_byte_cnt + 1;
				end else begin
					ip_check_sum[15:0] <= 16'hFFFF - ip_check_sum[15:0];
					state <= STATE_HEADER;
					snd_byte_cnt <= 0;					
				end
			end
			STATE_UDPHEADER: begin
				case (snd_byte_cnt)
				34: tdata <= UDP_PORT[15:8];
				35: tdata <= UDP_PORT[7:0];
				36: tdata <= PORT[15:8];
				37: tdata <= PORT[7:0];
				38: tdata <= udp_length[15:8];
				39: tdata <= udp_length[7:0];
				40: tdata <= 0;			// csum =0 - we can ignore this field
				41: begin
					tdata <= 0;
					state <= next_state;
					sdram_cnt <= 0;
				end
				endcase	
				if (tready) begin
					tvalid <= 1;
					snd_byte_cnt <= snd_byte_cnt + 1;
				end
			end
			STATE_SDRAMDATA: begin
				if (tready) begin
					case (sdram_cnt[1:0]) 
					2'd0: begin
						if (!sdram_wait) begin
							tdata <= sdram_data[31:24];
							sdram_data_copy <= sdram_data;
							tvalid <= 1;
							address <= address + 4;
							if (sdram_cnt + 4 < sdram_len) begin
								sdram_read <= 1;
								sdram_wait <= 1;
							end
							sdram_cnt <= sdram_cnt + 1;
						end
					end
					2'd1: begin
						tdata <= sdram_data_copy[23:16];
						tvalid <= 1;
						sdram_cnt <= sdram_cnt + 1;
					end
					2'd2: begin
						tdata <= sdram_data_copy[15:8];
						tvalid <= 1;
						sdram_cnt <= sdram_cnt + 1;
					end
					2'd3: begin
						if (sdram_cnt + 1 >= sdram_len) begin
							tlast <= 1;
							if (sdram_send_cnt + sdram_len >= CMD_len) begin
								state <= STATE_IDLE;
							end else begin
								snd_byte_cnt <= 0;
								sdram_send_cnt <= sdram_send_cnt + sdram_len;
								if (sdram_next_cnt > UDP_MAX_DATA) begin
									ip_byte_len <= UDP_MAX_DATA + 40;
									udp_length <= UDP_MAX_DATA + 20;
									sdram_len <= UDP_MAX_DATA;
									delaycnt <= DUMMY_DELAY;
								end else begin
									ip_byte_len <= sdram_next_cnt + 40;
									udp_length <= sdram_next_cnt + 20;
									sdram_len <= sdram_next_cnt;
									delaycnt <= DUMMY_DELAY + UDP_MAX_DATA - sdram_next_cnt;	// Dynamic delay for short packets
								end
								state <= STATE_DELAY;
								next_state <= STATE_SDRAM;
							end
						end
						tdata <= sdram_data_copy[7:0];
						tvalid <= 1;
						sdram_cnt <= sdram_cnt + 1;
					end
					endcase
				end
			end			
			default : begin
				state <= STATE_IDLE;
			end
		endcase

		if (dvalid && sdram_wait) begin
			sdram_data <= data;
			sdram_wait <= 0;
		end
		sdram_next_cnt <= CMD_len - sdram_send_cnt - sdram_len;
		rcvcnt <= rvalid & rlast;
		trcnt <= tvalid & tlast;
	end
	
	
//	Ethernet by Alex Forencich (GHz RGMII Ethernet MAC to the Digilent Genesys2 board)
	eth_mac_1g_rgmii_fifo #(
		.TARGET("XILINX"),
		.IODDR_STYLE("IODDR2"),
		.CLOCK_INPUT_STYLE("BUFIO2")
	) ethernet_mac (
		.gtx_clk(clk125),
		.gtx_clk90(clk125_90),
		.gtx_rst(reset),	// translate VME reset here
		.logic_clk(clk125),
		.logic_rst(reset),
	/*
	 * AXI input
	 */
		.tx_axis_tdata(tdata),
		.tx_axis_tvalid(tvalid),
		.tx_axis_tready(tready),
		.tx_axis_tlast(tlast),
		.tx_axis_tuser(tuser),
	/*
	 * AXI output
	 */
		.rx_axis_tdata(rdata),
		.rx_axis_tvalid(rvalid),
		.rx_axis_tready(rready),
		.rx_axis_tlast(rlast),
		.rx_axis_tuser(ruser),

	/*
	 * RGMII interface
	 */
		.rgmii_rx_clk(rgmii_rx_clk),
		.rgmii_rxd(rgmii_rxd),
		.rgmii_rx_ctl(rgmii_rx_ctl),
		.rgmii_tx_clk(rgmii_tx_clk),
		.rgmii_txd(rgmii_txd),
		.rgmii_tx_ctl(rgmii_tx_ctl),
		.mac_gmii_tx_en(mac_gmii_tx_en),		
	/*
	 * Status
	 */
		.tx_fifo_overflow(mac_status[0]),
		.tx_fifo_bad_frame(mac_status[1]),
		.tx_fifo_good_frame(mac_status[2]),
		.rx_error_bad_frame(mac_status[3]),
		.rx_error_bad_fcs(mac_status[4]),
		.rx_fifo_overflow(mac_status[5]),
		.rx_fifo_bad_frame(mac_status[6]),
		.rx_fifo_good_frame(mac_status[7]),
		.speed(mac_status[9:8]),
		.rx_fcs_reg(),
		.tx_fcs_reg(),
		.debug(),
	/*
	 * Configuration
	 */
		.ifg_delay(IPG_GAP)
	);

endmodule
