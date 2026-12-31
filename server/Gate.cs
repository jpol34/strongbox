// What stands between the network and Pode. Start-StrongboxSyncServer.ps1 compiles it.
//
// Pode 2.14.1 holds a body of any announced length in memory before it checks its limit, reads a
// chunked body only when it arrives whole, acts on headers of its own (Range, X-Pode-*), and answers
// its own errors with pages that show the address. So the gate reads each request itself, with
// limits, hands Pode the method and the path alone, and writes the answer itself. A route gets the
// rest as a Call.
//
// Anybody can send, and other servers run on the same machine. So everything that a request holds
// before its sign-in has a bound: connections, bytes of bodies, and the time for each step. Answers have one
// of their own, because a device that is stolen has a token.

using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Reflection;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using Pode.Adapters.Listeners;
using Pode.Protocols.Common.Contexts;
using Pode.Protocols.Http;
using Pode.Transport.Sockets;

namespace Strongbox.Sync
{
    /// <summary>One request, and the answer that a route gives it.</summary>
    public sealed class Call
    {
        public string Method = "-";
        public string Path = "";
        public string Query = "";
        public string Authorization;
        public string Address = "";
        public byte[] Body = Array.Empty<byte>();
        /// <summary>The body was above the limit of the gate and is not here.</summary>
        public bool BodyTooLarge;

        public int Status;
        /// <summary>JSON in UTF-8.</summary>
        public byte[] Answer;
        /// <summary>The route as it was added and the ID of the member, for the log.</summary>
        public string Route = "-";
        public string Device = "-";

        internal Sender Sender;
        internal int HeldBytes;
        internal int HeldAnswerBytes;
        internal readonly TaskCompletionSource<bool> Done = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);

        internal void Refuse(int status, string word)
        {
            Status = status;
            Answer = Encoding.ASCII.GetBytes("{\"error\":\"" + word + "\"}");
        }
    }

    /// <summary>What the open connections of one address hold.</summary>
    sealed class Sender
    {
        public string Address;
        public int Connections;
        public long HeldBytes;
        public long HeldAnswerBytes;
    }

    public sealed class Gate : IDisposable
    {
        public const int MostBodyBytes = 1048576;
        const int MostHeadBytes = 32768;

        // The bounds. Tests set others before Open.
        /// <summary>For one read or write to bring something.</summary>
        public double PatienceSeconds = 30;
        /// <summary>For the whole head.</summary>
        public double HeadSeconds = 30;
        /// <summary>For the whole body, and for the whole answer.</summary>
        public double BodySeconds = 120;
        /// <summary>
        /// Linux gives a process 1,024 open files unless told otherwise. The rest is for the database, Pode
        /// and PowerShell. One connection more waits in the system, unaccepted, until another ends.
        /// </summary>
        public int MostConnections = 800;
        /// <summary>Of these, for one address. The ten devices of a vault can share one.</summary>
        public int MostConnectionsOfOne = 20;
        /// <summary>For all bodies, from before their first byte is read until their answer is there.</summary>
        public long MostHeldBytes = 64 * 1048576;
        /// <summary>Of these, for one address. The ten devices of a vault can share one and send the largest body at once.</summary>
        public long MostHeldBytesOfOne = 12 * 1048576;
        /// <summary>
        /// For the answers that are on their way to clients. Apart from the room for bodies, which anybody can fill
        /// without a token: that would keep the devices from reading.
        /// </summary>
        public long MostHeldAnswerBytes = 64 * 1048576;
        /// <summary>Of these, for one address.</summary>
        public long MostHeldAnswerBytesOfOne = 12 * 1048576;
        /// <summary>
        /// An answer up to this size needs no room, and the bound on connections holds for it. No request without the
        /// token of a member gets a larger one.
        /// </summary>
        public int SmallAnswerBytes = 16384;
        /// <summary>For tests: a file that gets a line when a request starts to wait for its turn, and when its route begins.</summary>
        public string TurnFile;

        readonly Dictionary<string, Sender> _senders = new Dictionary<string, Sender>();
        long _heldBytes;
        long _heldAnswerBytes;
        SemaphoreSlim _turns;
        readonly Socket _door;
        readonly Log _log;
        Log _turnLog;
        readonly CancellationTokenSource _stop = new CancellationTokenSource();
        PodeHttpListener _pode;
        PodeSocket _podeSocket;

        /// <summary>Takes the port. Who connects waits until Open.</summary>
        public Gate(int port, Log log)
        {
            _log = log;
            _door = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
            if (OperatingSystem.IsWindows()) { _door.ExclusiveAddressUse = true; }
            _door.Bind(new IPEndPoint(IPAddress.Loopback, port));
            _door.Listen(512);
        }

        /// <summary>Closes the port that Pode opened for itself and lets the requests in, as many at once as Pode has threads.</summary>
        public void Open(PodeHttpListener pode, int threads)
        {
            var field = typeof(PodeListener).GetField("Sockets", BindingFlags.NonPublic | BindingFlags.Instance);
            var sockets = field?.GetValue(pode) as List<PodeSocket>;
            if (sockets == null || sockets.Count != 1) { throw new InvalidOperationException("This version of Pode is not the one that the gate knows."); }
            _podeSocket = sockets[0];
            foreach (var endpoint in new List<PodeEndpoint>(_podeSocket.Endpoints)) { endpoint.Dispose(); }
            sockets.Clear();
            _pode = pode;
            _turns = new SemaphoreSlim(threads);
            if (TurnFile != null) { _turnLog = new Log(TurnFile, long.MaxValue); }
            _ = Task.Run(AcceptAsync);
        }

        public void Dispose()
        {
            _stop.Cancel();
            _door.Dispose();
        }

        async Task AcceptAsync()
        {
            var places = new SemaphoreSlim(MostConnections);
            while (!_stop.IsCancellationRequested)
            {
                try
                {
                    await places.WaitAsync(_stop.Token).ConfigureAwait(false);
                    Socket client = null;
                    try { client = await _door.AcceptAsync(_stop.Token).ConfigureAwait(false); }
                    finally { if (client == null) { places.Release(); } }
                    _ = Task.Run(async () =>
                    {
                        try { await ServeAsync(client).ConfigureAwait(false); }
                        finally { places.Release(); }
                    });
                }
                catch (Exception) when (_stop.IsCancellationRequested) { return; }
                // On Windows, a client that left before it was accepted. The next one can be accepted at once.
                catch (SocketException e) when (e.SocketErrorCode == SocketError.ConnectionReset || e.SocketErrorCode == SocketError.ConnectionAborted) { }
                // Such as too many open files, which pass when other connections end.
                catch (SocketException) { await Task.Delay(100).ConfigureAwait(false); }
            }
        }

        async Task ServeAsync(Socket client)
        {
            using (client)
            {
                var clock = Stopwatch.StartNew();
                var call = new Call();
                try
                {
                    client.NoDelay = true;
                    call.Address = ((IPEndPoint)client.RemoteEndPoint).Address.ToString();
                    var reader = new Reader(client, PatienceSeconds);
                    // False when the client left.
                    if (!await ReadAsync(call, reader).ConfigureAwait(false)) { return; }
                    if (call.Status == 0 && !await RouteAsync(call, reader).ConfigureAwait(false)) { return; }
                    Release(call);
                    if (!HoldAnswer(call)) { call.Refuse(503, "busy"); }
                    _log.Write(call.Method + " " + call.Route + " " + call.Status + " " + clock.ElapsedMilliseconds + "ms " + call.Device);
                    await SendAsync(client, call).ConfigureAwait(false);
                    if (!reader.AtEnd) { await reader.DrainAsync().ConfigureAwait(false); }
                }
                // The client left, or a time was over.
                catch (Exception e) when (e is SocketException || e is OperationCanceledException || e is ObjectDisposedException || e is IOException) { }
                catch (Exception e) { _log.Write("gate " + e.GetType().Name); }
                finally { Leave(call); }
            }
        }

        /// <summary>One address can be written in several ways, and one host with IPv6 usually has all that begin with its 64 bits.</summary>
        static string SenderOf(IPAddress address)
        {
            if (address.IsIPv4MappedToIPv6) { address = address.MapToIPv4(); }
            if (address.AddressFamily != AddressFamily.InterNetworkV6) { return address.ToString(); }
            var bytes = address.GetAddressBytes();
            Array.Clear(bytes, 8, 8);
            return new IPAddress(bytes).ToString();
        }

        /// <summary>Counts the connection for its address, or returns false when that has its share.</summary>
        bool Enter(Call call)
        {
            lock (_senders)
            {
                if (!_senders.TryGetValue(call.Address, out var sender)) { sender = new Sender { Address = call.Address }; }
                if (sender.Connections >= MostConnectionsOfOne) { return false; }
                sender.Connections++;
                _senders[sender.Address] = sender;
                call.Sender = sender;
                return true;
            }
        }

        /// <summary>Reserves the bytes of a body, or returns false when there is no room.</summary>
        bool Hold(Call call, int bytes)
        {
            lock (_senders)
            {
                if (_heldBytes + bytes > MostHeldBytes || call.Sender.HeldBytes + bytes > MostHeldBytesOfOne) { return false; }
                _heldBytes += bytes;
                call.Sender.HeldBytes += bytes;
                call.HeldBytes = bytes;
                return true;
            }
        }

        void Release(Call call)
        {
            call.Body = Array.Empty<byte>();
            lock (_senders)
            {
                if (call.HeldBytes == 0) { return; }
                _heldBytes -= call.HeldBytes;
                call.Sender.HeldBytes -= call.HeldBytes;
                call.HeldBytes = 0;
            }
        }

        /// <summary>
        /// Reserves the bytes of an answer until the connection ends, or returns false when there is no room. What is no
        /// GET may have stored something, so its answer is always sent. It is not counted, because that would only take
        /// room from the devices that read, and none is much larger than one envelope of an item.
        /// </summary>
        bool HoldAnswer(Call call)
        {
            var bytes = call.Answer.Length;
            if (call.Method != "GET" || bytes <= SmallAnswerBytes) { return true; }
            lock (_senders)
            {
                if (_heldAnswerBytes + bytes > MostHeldAnswerBytes || call.Sender.HeldAnswerBytes + bytes > MostHeldAnswerBytesOfOne) { return false; }
                _heldAnswerBytes += bytes;
                call.Sender.HeldAnswerBytes += bytes;
                call.HeldAnswerBytes = bytes;
                return true;
            }
        }

        void Leave(Call call)
        {
            Release(call);
            lock (_senders)
            {
                if (call.Sender == null) { return; }
                _heldAnswerBytes -= call.HeldAnswerBytes;
                call.Sender.HeldAnswerBytes -= call.HeldAnswerBytes;
                call.HeldAnswerBytes = 0;
                if (--call.Sender.Connections == 0) { _senders.Remove(call.Sender.Address); }
                call.Sender = null;
            }
        }

        async Task<bool> ReadAsync(Call call, Reader reader)
        {
            string head;
            using (var time = new CancellationTokenSource(TimeSpan.FromSeconds(HeadSeconds)))
            {
                head = await reader.HeadAsync(MostHeadBytes, time.Token).ConfigureAwait(false);
            }
            if (head == null) { return false; }
            if (!ParseHead(call, head, out var length, out var chunked)) { call.Refuse(400, "bad-request"); return true; }
            if (!Enter(call))
            {
                call.Refuse(503, "busy");
                // This sender should not have the connection, so it keeps it only until the answer had time to arrive.
                reader.DrainTime = TimeSpan.FromSeconds(2);
                reader.AtEnd = length == 0 && !chunked;
                return true;
            }
            if (length > MostBodyBytes) { call.BodyTooLarge = true; return true; }
            if (length == 0 && !chunked) { reader.AtEnd = true; return true; }
            // The length of chunks is not known, so they get room for the largest body.
            if (!Hold(call, chunked ? MostBodyBytes : (int)length)) { call.Refuse(503, "busy"); return true; }
            using (var time = new CancellationTokenSource(TimeSpan.FromSeconds(BodySeconds)))
            {
                if (chunked) { return await ReadChunksAsync(call, reader, time.Token).ConfigureAwait(false); }
                var body = new byte[length];
                if (!await reader.BytesAsync(body, 0, body.Length, time.Token).ConfigureAwait(false)) { return false; }
                call.Body = body;
                reader.AtEnd = true;
                return true;
            }
        }

        static async Task<bool> ReadChunksAsync(Call call, Reader reader, CancellationToken stop)
        {
            var body = new byte[MostBodyBytes];
            var length = 0;
            var end = new byte[2];
            while (true)
            {
                var line = await reader.LineAsync(MostHeadBytes, stop).ConfigureAwait(false);
                if (line == null) { return false; }
                var size = ChunkSize(line);
                if (size < 0) { call.Refuse(400, "bad-request"); return true; }
                if (size == 0) { break; }
                if (length + size > MostBodyBytes) { call.BodyTooLarge = true; return true; }
                if (!await reader.BytesAsync(body, length, (int)size, stop).ConfigureAwait(false)
                    || !await reader.BytesAsync(end, 0, 2, stop).ConfigureAwait(false)) { return false; }
                if (end[0] != '\r' || end[1] != '\n') { call.Refuse(400, "bad-request"); return true; }
                length += (int)size;
            }
            // The lines after the last chunk say nothing that a route needs.
            for (var left = MostHeadBytes; ;)
            {
                var line = await reader.LineAsync(left, stop).ConfigureAwait(false);
                if (line == null) { return false; }
                if (line.Length == 0) { break; }
                left -= line.Length + 2;
                if (left < 2) { call.Refuse(400, "bad-request"); return true; }
            }
            Array.Resize(ref body, length);
            call.Body = body;
            reader.AtEnd = true;
            return true;
        }

        static long ChunkSize(string line)
        {
            var digits = line.Split(';')[0].TrimEnd(' ', '\t');
            if (digits.Length == 0) { return -1; }
            long size = 0;
            foreach (var c in digits)
            {
                if (!Uri.IsHexDigit(c)) { return -1; }
                // What is above the limit stays above it, however many digits follow.
                size = Math.Min(size * 16 + Convert.ToInt32(c.ToString(), 16), int.MaxValue);
            }
            return size;
        }

        static bool ParseHead(Call call, string head, out long length, out bool chunked)
        {
            length = 0;
            chunked = false;
            foreach (var c in head) { if ((c < ' ' && c != '\r' && c != '\n' && c != '\t') || c == '\x7f') { return false; } }
            var lines = head.Split("\r\n");
            var first = lines[0].Split(' ');
            if (first.Length != 3 || !IsToken(first[0]) || !first[1].StartsWith('/') || (first[2] != "HTTP/1.1" && first[2] != "HTTP/1.0")) { return false; }
            var query = first[1].IndexOf('?');
            call.Path = query < 0 ? first[1] : first[1].Substring(0, query);
            call.Query = query < 0 ? "" : first[1].Substring(query + 1);

            string announced = null, transfer = null, forwarded = null;
            foreach (var line in new ArraySegment<string>(lines, 1, lines.Length - 1))
            {
                var colon = line.IndexOf(':');
                if (colon < 0 || line.IndexOfAny(new[] { '\r', '\n' }) >= 0 || !IsToken(line.Substring(0, colon))) { return false; }
                var value = line.Substring(colon + 1).Trim(' ', '\t');
                switch (line.Substring(0, colon).ToLowerInvariant())
                {
                    // Of two there is no telling which one is meant, so the values are joined and fit nothing.
                    case "authorization": call.Authorization = call.Authorization == null ? value : call.Authorization + ", " + value; break;
                    case "cf-connecting-ip": forwarded = forwarded == null ? value : forwarded + ", " + value; break;
                    case "content-length": announced = announced == null ? value : announced + ", " + value; break;
                    case "transfer-encoding": transfer = transfer == null ? value : transfer + ", " + value; break;
                }
            }
            if (IPAddress.TryParse(forwarded, out var address)) { call.Address = SenderOf(address); }
            if (transfer != null)
            {
                chunked = string.Equals(transfer, "chunked", StringComparison.OrdinalIgnoreCase);
                if (!chunked || announced != null) { return false; }
            }
            if (announced != null)
            {
                if (announced.Length == 0) { return false; }
                foreach (var c in announced)
                {
                    if (c < '0' || c > '9') { return false; }
                    length = Math.Min(length * 10 + (c - '0'), int.MaxValue);
                }
            }
            if (first[0] == "GET" || first[0] == "PUT" || first[0] == "POST" || first[0] == "DELETE") { call.Method = first[0]; }
            return true;
        }

        static bool IsToken(string text)
        {
            foreach (var c in text) { if (!char.IsAsciiLetterOrDigit(c) && "!#$%&'*+-.^_`|~".IndexOf(c) < 0) { return false; } }
            return text.Length > 0;
        }

        /// <summary>Lets a route answer, or returns false when the client left before its turn came.</summary>
        async Task<bool> RouteAsync(Call call, Reader reader)
        {
            if (call.Method == "-") { call.Refuse(404, "not-found"); return true; }
            // Pode decodes a path and resolves its dots. No route has such a character, so a path with
            // one keeps its place, and an ID with one is still refused after the sign-in.
            var path = new StringBuilder(call.Path);
            for (var i = 0; i < path.Length; i++) { if (!char.IsAsciiLetterOrDigit(path[i]) && path[i] != '/' && path[i] != '-') { path[i] = '~'; } }

            _turnLog?.Write("waits " + call.Method + " " + call.Path);
            if (!await TurnAsync(reader).ConfigureAwait(false)) { return false; }
            try
            {
                _turnLog?.Write("begins " + call.Method + " " + call.Path);
                var context = new CallContext(call, _podeSocket, _pode);
                await context.Initialise().ConfigureAwait(false);
                await context.Request.Strategy.Parse(Encoding.ASCII.GetBytes(call.Method + " " + path + " HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"), _stop.Token).ConfigureAwait(false);
                _pode.AddContext(context);
                // The route may store from here on, so nobody looks after the client any more.
                await call.Done.Task.WaitAsync(_stop.Token).ConfigureAwait(false);
                return true;
            }
            finally { _turns.Release(); }
        }

        /// <summary>Waits for a free thread of Pode, first come first served. True when it is taken, false when the client left.</summary>
        async Task<bool> TurnAsync(Reader reader)
        {
            using (var stop = CancellationTokenSource.CreateLinkedTokenSource(_stop.Token))
            {
                var turn = _turns.WaitAsync(stop.Token);
                while (!turn.IsCompleted && await Task.WhenAny(turn, Task.Delay(1000)).ConfigureAwait(false) != turn)
                {
                    if (reader.HasLeft()) { stop.Cancel(); break; }
                }
                // Throws when it was cancelled, unless the turn had come by then.
                await turn.ConfigureAwait(false);
            }
            var here = false;
            try { here = !reader.HasLeft(); }
            finally { if (!here) { _turns.Release(); } }
            return here;
        }

        async Task SendAsync(Socket client, Call call)
        {
            var head = Encoding.ASCII.GetBytes("HTTP/1.1 " + call.Status + " " + ((HttpStatusCode)call.Status) + "\r\n"
                + "Content-Type: application/json\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: " + call.Answer.Length + "\r\n\r\n");
            // The start of the answer goes out with the head. The rest is not copied, because the answer can be large.
            var start = Math.Min(1024, call.Answer.Length);
            var first = new byte[head.Length + start];
            head.CopyTo(first, 0);
            Buffer.BlockCopy(call.Answer, 0, first, head.Length, start);
            using (var time = new CancellationTokenSource(TimeSpan.FromSeconds(BodySeconds)))
            {
                await SendAsync(client, first, time.Token).ConfigureAwait(false);
                await SendAsync(client, call.Answer.AsMemory(start), time.Token).ConfigureAwait(false);
            }
            client.Shutdown(SocketShutdown.Send);
        }

        async Task SendAsync(Socket client, ReadOnlyMemory<byte> bytes, CancellationToken stop)
        {
            while (bytes.Length > 0)
            {
                using (var patience = CancellationTokenSource.CreateLinkedTokenSource(stop))
                {
                    patience.CancelAfter(TimeSpan.FromSeconds(PatienceSeconds));
                    var sent = await client.SendAsync(bytes.Slice(0, Math.Min(65536, bytes.Length)), SocketFlags.None, patience.Token).ConfigureAwait(false);
                    bytes = bytes.Slice(sent);
                }
            }
        }

        sealed class Reader
        {
            readonly Socket _client;
            readonly TimeSpan _patience;
            readonly byte[] _buffer = new byte[16384];
            int _at, _end;
            /// <summary>Nothing of the request is left to read before the connection ends.</summary>
            public bool AtEnd;
            /// <summary>How long to read on after the answer.</summary>
            public TimeSpan DrainTime;

            public Reader(Socket client, double patienceSeconds)
            {
                _client = client;
                _patience = TimeSpan.FromSeconds(patienceSeconds);
                DrainTime = _patience;
            }

            async Task<bool> FillAsync(CancellationToken stop)
            {
                _at = 0;
                _end = 0;
                using (var patience = CancellationTokenSource.CreateLinkedTokenSource(stop))
                {
                    patience.CancelAfter(_patience);
                    _end = await _client.ReceiveAsync(_buffer.AsMemory(), SocketFlags.None, patience.Token).ConfigureAwait(false);
                }
                return _end > 0;
            }

            /// <summary>The next line without its end, or null when the client left. A longer one than the limit ends there.</summary>
            public async Task<string> LineAsync(int most, CancellationToken stop)
            {
                var line = new StringBuilder();
                while (line.Length < most)
                {
                    if (_at == _end && !await FillAsync(stop).ConfigureAwait(false)) { return null; }
                    var c = (char)_buffer[_at++];
                    if (c == '\n' && line.Length > 0 && line[line.Length - 1] == '\r') { line.Length--; return line.ToString(); }
                    line.Append(c);
                }
                return line.ToString();
            }

            /// <summary>The first line and the headers. What is no head, or a longer one, comes back as far as it was read.</summary>
            public async Task<string> HeadAsync(int most, CancellationToken stop)
            {
                var head = new StringBuilder();
                while (true)
                {
                    var line = await LineAsync(most - head.Length, stop).ConfigureAwait(false);
                    if (line == null) { return null; }
                    if (line.Length == 0 && head.Length > 0) { return head.ToString(); }
                    if (head.Length > 0) { head.Append("\r\n"); }
                    head.Append(line);
                    if (head.Length + 2 >= most || line.Length == 0) { return ""; }
                }
            }

            /// <summary>Reads this many bytes into the array, or returns false when the client left.</summary>
            public async Task<bool> BytesAsync(byte[] into, int at, int count, CancellationToken stop)
            {
                while (count > 0)
                {
                    if (_at == _end && !await FillAsync(stop).ConfigureAwait(false)) { return false; }
                    var some = Math.Min(_end - _at, count);
                    Buffer.BlockCopy(_buffer, _at, into, at, some);
                    _at += some;
                    at += some;
                    count -= some;
                }
                return true;
            }

            /// <summary>
            /// For a request that was read: whether its client closed the connection, or its own side of it.
            /// What else the client sent is dropped, because it would hide that.
            /// </summary>
            public bool HasLeft()
            {
                try
                {
                    for (var n = 0; n < 4 && _client.Poll(0, SelectMode.SelectRead); n++) { if (_client.Receive(_buffer) == 0) { return true; } }
                    return false;
                }
                catch (SocketException) { return true; }
            }

            /// <summary>Reads on and keeps nothing. A connection closed over unread bytes can take the answer with it.</summary>
            public async Task DrainAsync()
            {
                using (var stop = new CancellationTokenSource(DrainTime))
                {
                    while (await FillAsync(stop.Token).ConfigureAwait(false)) { }
                }
            }
        }

        /// <summary>What Pode works on. Its socket is connected to nothing.</summary>
        sealed class CallContext : PodeHttpContext
        {
            readonly Call _call;

            public CallContext(Call call, PodeSocket socket, IPodeListener listener)
                : base(new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp), socket, listener)
            {
                _call = call;
                Data["Call"] = call;
            }

            public override Task Initialise()
            {
                NewResponse();
                NewRequest();
                return Task.CompletedTask;
            }

            protected override void NewResponse() { Response = new CallResponse(this, _call); }
        }

        /// <summary>Pode is done with a request when it disposes of the response.</summary>
        sealed class CallResponse : PodeHttpResponse
        {
            readonly Call _call;
            public CallResponse(PodeHttpContext context, Call call) : base(context) { _call = call; }

            public override void Dispose()
            {
                if (IsDisposed) { return; }
                // Pode finds the route, so no route has answered when there is none.
                if (_call.Status == 0 || _call.Answer == null)
                {
                    if (StatusCode == 404 || StatusCode == 405) { _call.Refuse(404, "not-found"); }
                    else { _call.Refuse(500, "server-error"); }
                }
                base.Dispose();
                _call.Done.TrySetResult(true);
            }
        }
    }

    /// <summary>A log that keeps its newest part.</summary>
    public sealed class Log
    {
        readonly string _path;
        readonly long _most;
        readonly object _turn = new object();
        FileStream _file;

        public Log(string path, long most)
        {
            _path = path;
            _most = most;
            Open();
            if (_file.Length > _most) { Cut(0); }
        }

        void Open() { _file = new FileStream(_path, FileMode.Append, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete); }

        public void Write(string text)
        {
            var line = Encoding.UTF8.GetBytes(DateTime.UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z' ") + text.Replace('\r', ' ').Replace('\n', ' ') + "\n");
            lock (_turn)
            {
                // A request does not fail because its line cannot be written.
                try
                {
                    if (_file == null) { Open(); }
                    if (line.Length > _most / 2) { return; }
                    if (_file.Length + line.Length > _most) { Cut(line.Length); }
                    _file.Write(line, 0, line.Length);
                    _file.Flush();
                }
                catch (IOException) { }
                catch (UnauthorizedAccessException) { }
            }
        }

        // Leaves a tenth free, so not every line that follows cuts again.
        void Cut(long room)
        {
            _file.Dispose();
            _file = null;
            byte[] rest;
            using (var old = new FileStream(_path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                var keep = Math.Max(0, Math.Min(old.Length, _most - _most / 10 - room));
                old.Seek(old.Length - keep, SeekOrigin.Begin);
                rest = new byte[keep];
                old.ReadExactly(rest);
            }
            var start = Array.IndexOf(rest, (byte)'\n') + 1;
            using (var cut = new FileStream(_path + ".new", FileMode.Create, FileAccess.Write)) { cut.Write(rest, start, rest.Length - start); }
            File.Move(_path + ".new", _path, true);
            Open();
        }
    }

    /// <summary>An envelope as a device sends it, without the fields that the server adds or does not know.</summary>
    public sealed class Envelope
    {
        public string itemId { get; set; }
        public long revision { get; set; }
        public long keyEpoch { get; set; }
        public string keyHash { get; set; }
        public string nonce { get; set; }
        public string tag { get; set; }
        public string ciphertext { get; set; }
        public string signature { get; set; }
    }

    /// <summary>What a device says about itself, with the fields of docs/SYNC-API.md alone.</summary>
    public sealed class Report
    {
        public string deviceId { get; set; }
        public string name { get; set; }
        public string at { get; set; }
        public string recoveryFingerprint { get; set; }
        public Check[] checks { get; set; }
    }

    /// <summary>What write-health says about the machine of the server.</summary>
    public sealed class MachineHealth
    {
        public string at { get; set; }
        public Check[] checks { get; set; }
    }

    public sealed class Check
    {
        public string name { get; set; }
        public string level { get; set; }
        public string since { get; set; }
        public string text { get; set; }
    }

    /// <summary>
    /// The JSON of a request. Each method reads one field and notes what is wrong with it, and Refused is
    /// the answer that comes first in the order of docs/SYNC-API.md, or 0.
    /// </summary>
    public sealed class RequestBody
    {
        static readonly int[] Order = { 413, 400, 403 };
        readonly JsonElement _root;
        public int Refused { get; private set; }

        public RequestBody(byte[] bytes)
        {
            try
            {
                // The parser leaves a text that is no UTF-8, or that holds half of a surrogate pair, for later. It would
                // throw then for each one, and a body has room for 90,000 of them.
                new UTF8Encoding(false, true).GetCharCount(bytes);
                var reader = new Utf8JsonReader(bytes);
                while (reader.Read())
                {
                    if ((reader.TokenType == JsonTokenType.PropertyName || reader.TokenType == JsonTokenType.String)
                        && reader.ValueSpan.IndexOf((byte)'\\') >= 0) { reader.GetString(); }
                }
                _root = JsonDocument.Parse(bytes).RootElement;
                if (_root.ValueKind != JsonValueKind.Object) { Refuse(400); }
            }
            catch (Exception e) when (e is JsonException || e is ArgumentException || e is InvalidOperationException) { Refuse(400); }
        }

        public void Refuse(int status)
        {
            if (Refused == 0 || Array.IndexOf(Order, status) < Array.IndexOf(Order, Refused)) { Refused = status; }
        }

        public long Number(string name, long least) { return Number(_root, name, least); }

        /// <summary>
        /// The texts of these fields, or null for a body that is no object. A field that is missing or null is null,
        /// and one that is no text or stands there twice is false.
        /// </summary>
        public Hashtable Texts(params string[] names)
        {
            if (_root.ValueKind != JsonValueKind.Object) { return null; }
            var texts = new Hashtable();
            foreach (var name in names) { texts[name] = null; }
            var seen = new HashSet<string>();
            foreach (var property in _root.EnumerateObject())
            {
                var name = property.Name;
                if (!texts.ContainsKey(name)) { continue; }
                if (!seen.Add(name)) { texts[name] = false; }
                else if (property.Value.ValueKind != JsonValueKind.Null) { texts[name] = (object)TextOf(property.Value) ?? false; }
            }
            return texts;
        }

        /// <summary>The envelope of an item: kept is false for a revision, which starts at 1, and true for one with revision 0.</summary>
        public Envelope Envelope(string name, bool kept, int mostBytes, string itemId, string deviceId)
        {
            return Envelope(Field(_root, name), kept, mostBytes, itemId, deviceId);
        }

        public Envelope[] KeptEnvelopes(string name, bool optional, int mostBytes, string itemId, string deviceId)
        {
            var list = Field(_root, name);
            if (list.ValueKind != JsonValueKind.Array)
            {
                if (!optional || !IsMissing(list)) { Refuse(400); }
                return Array.Empty<Envelope>();
            }
            var envelopes = new List<Envelope>();
            foreach (var one in list.EnumerateArray()) { envelopes.Add(Envelope(one, true, mostBytes, itemId, deviceId)); }
            return envelopes.ToArray();
        }

        public Report Report()
        {
            var fingerprint = Field(_root, "recoveryFingerprint");
            return new Report
            {
                deviceId = Hex(_root, "deviceId", 32),
                name = Words(_root, "name"),
                at = Time(_root, "at"),
                recoveryFingerprint = IsMissing(fingerprint) ? null : Hex(_root, "recoveryFingerprint", 16),
                checks = Checks(false)
            };
        }

        public MachineHealth MachineHealth()
        {
            // write-health puts a ? for a character it does not know, so two of its checks can have one name.
            return new MachineHealth { at = Time(_root, "at"), checks = Checks(true) };
        }

        Check[] Checks(bool alsoAlike)
        {
            var list = Field(_root, "checks");
            if (list.ValueKind != JsonValueKind.Array) { Refuse(400); return Array.Empty<Check>(); }
            var checks = new List<Check>();
            // Readers in PowerShell find a name in any case.
            var names = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (var one in list.EnumerateArray())
            {
                var check = new Check { name = Words(one, "name"), level = Text(one, "level"), since = Time(one, "since"), text = Text(one, "text") };
                if (check.level != "ok" && check.level != "note" && check.level != "bad") { Refuse(400); }
                if (check.text != null && check.text.Contains('\0')) { Refuse(400); }
                if (check.name != null && !names.Add(check.name) && !alsoAlike) { Refuse(400); }
                checks.Add(check);
            }
            return checks.ToArray();
        }

        Envelope Envelope(JsonElement from, bool kept, int mostBytes, string itemId, string deviceId)
        {
            if (from.ValueKind != JsonValueKind.Object) { Refuse(400); return null; }
            var envelope = new Envelope
            {
                itemId = Hex(from, "itemId", 64),
                revision = Number(from, "revision", kept ? 0 : 1),
                keyEpoch = Number(from, "keyEpoch", 1),
                keyHash = Hex(from, "keyHash", 64),
                nonce = Base64(from, "nonce", 12, 12),
                tag = Base64(from, "tag", 16, 16),
                ciphertext = Text(from, "ciphertext"),
                signature = Base64(from, "signature", 64, 64)
            };
            // Judged by the length of its text, because this comes before its form.
            if (envelope.ciphertext != null && envelope.ciphertext.Length > (mostBytes + 2) / 3 * 4) { Refuse(413); }
            else { Base64(from, "ciphertext", 1, mostBytes); }
            if (kept && envelope.revision != 0) { Refuse(400); }
            if (!string.Equals(envelope.itemId, itemId, StringComparison.Ordinal)) { Refuse(400); }
            if (!IsMissing(Field(from, "deviceId")))
            {
                var sender = Hex(from, "deviceId", 32);
                if (sender != null && !string.Equals(sender, deviceId, StringComparison.Ordinal)) { Refuse(403); }
            }
            return envelope;
        }

        long Number(JsonElement from, string name, long least)
        {
            var field = Field(from, name);
            if (field.ValueKind == JsonValueKind.Number && field.TryGetInt64(out var number) && number >= least) { return number; }
            Refuse(400);
            return least;
        }

        string Hex(JsonElement from, string name, int digits)
        {
            var text = Text(from, name);
            if (IsHex(text, digits)) { return text; }
            Refuse(400);
            return null;
        }

        // A text that is not empty.
        string Words(JsonElement from, string name)
        {
            var text = Text(from, name);
            if (text != null && (text.Length == 0 || text.Contains('\0'))) { Refuse(400); }
            return text;
        }

        string Time(JsonElement from, string name)
        {
            var text = Text(from, name);
            if (text != null && !DateTime.TryParseExact(text, "yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture, DateTimeStyles.None, out _)) { Refuse(400); }
            return text;
        }

        string Base64(JsonElement from, string name, int least, int most)
        {
            var text = Text(from, name);
            if (text == null) { return null; }
            var bytes = new byte[text.Length / 4 * 3];
            // Only one text stands for some bytes. The decoder also takes others, such as one with blanks.
            if (Convert.TryFromBase64String(text, bytes, out var count) && count >= least && count <= most
                && string.Equals(Convert.ToBase64String(bytes, 0, count), text, StringComparison.Ordinal)) { return text; }
            Refuse(400);
            return null;
        }

        string Text(JsonElement from, string name)
        {
            var text = TextOf(Field(from, name));
            if (text == null) { Refuse(400); }
            return text;
        }

        static string TextOf(JsonElement field)
        {
            return field.ValueKind == JsonValueKind.String ? field.GetString() : null;
        }

        // A field that stands there twice has no value that everyone would read alike.
        JsonElement Field(JsonElement from, string name)
        {
            JsonElement found = default;
            if (from.ValueKind != JsonValueKind.Object) { return found; }
            var times = 0;
            foreach (var property in from.EnumerateObject())
            {
                if (!string.Equals(property.Name, name, StringComparison.Ordinal)) { continue; }
                found = property.Value;
                times++;
            }
            if (times > 1) { Refuse(400); }
            return found;
        }

        static bool IsMissing(JsonElement field) { return field.ValueKind == JsonValueKind.Undefined || field.ValueKind == JsonValueKind.Null; }

        public static bool IsHex(string text, int digits)
        {
            if (text == null || text.Length != digits) { return false; }
            foreach (var c in text) { if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) { return false; } }
            return true;
        }
    }
}
