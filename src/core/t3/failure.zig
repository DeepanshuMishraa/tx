//! Plain-language explanations for the errors talking to T3 can raise, so a
//! notice says what went wrong and what to do instead of naming a Zig error.
//! Pure: no I/O.

/// What happened and what to do, or null when `err` has no specific advice
/// and the caller should name the error itself.
pub fn explain(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.ConnectionRefused,
        error.ConnectionResetByPeer,
        error.ConnectionTimedOut,
        error.NetworkUnreachable,
        error.HostUnreachable,
        error.T3ConnectTimedOut,
        error.WebSocketClosed,
        error.BrokenPipe,
        => "can't reach the T3 server. Open T3 Code (or start its server), then try again.",
        error.T3ReplyTimedOut => "T3 didn't answer in time. It may be busy or stuck; check that T3 Code is responding, then try again.",
        error.T3SignInRequired, error.InvalidT3Credential => "T3 refused Tx's sign-in. Delete ~/.tx/t3/access-token and restart Tx to pair again.",
        error.T3ServerStartFailed => "Tx started `t3 serve`, but the T3 server didn't answer within 30 seconds. Run `t3 serve` in a terminal to see why, then retry.",
        error.T3CliUnavailable => "the `t3` command isn't on PATH, so Tx can't pair with T3. Install T3 Code's CLI, then restart Tx.",
        error.T3PairingCommandFailed, error.InvalidT3PairingResponse => "pairing with T3 failed. Run `t3 auth session issue --token-only` to see why, then restart Tx.",
        error.IncompatibleT3Protocol => "this T3 server speaks a different protocol version. Update T3 Code and Tx so they match.",
        error.T3UpgradeRejected, error.InvalidT3Upgrade => "the T3 server refused the connection. Check that the saved server URL points at T3 Code.",
        error.InvalidT3Port, error.InvalidT3Home => "T3's runtime file is unreadable. Restart T3 Code so it writes ~/.t3/userdata/server-runtime.json again.",
        else => null,
    };
}
