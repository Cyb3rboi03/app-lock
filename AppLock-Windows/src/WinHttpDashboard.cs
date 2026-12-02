using System;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;

namespace AppLockWindows
{
    public interface IWinDashboardDelegate
    {
        Dictionary<string, object> GetDashboardSnapshot();
        Dictionary<string, object> SetupVault(Dictionary<string, object> payload);
        Dictionary<string, object> ToggleAppLock(Dictionary<string, object> payload);
        Dictionary<string, object> LockAppsBatch(Dictionary<string, object> payload);
        Dictionary<string, object> UnlockAppWithFaceOrPassword(Dictionary<string, object> payload);
        Dictionary<string, object> BrowseAndAddApp();
        Dictionary<string, object> AddAppByPath(Dictionary<string, object> payload);
        Dictionary<string, object> PickAndLockFileOrFolder(bool isDirectory, bool keepShortcut);
        Dictionary<string, object> LockFilesByPaths(Dictionary<string, object> payload);
        Dictionary<string, object> UnlockFile(string fileId, Dictionary<string, object> payload);
        Dictionary<string, object> RelockFile(string fileId);
        Dictionary<string, object> RestoreFilePermanently(string fileId);
        Dictionary<string, object> UpdateSettings(Dictionary<string, object> payload);
        Dictionary<string, object> ChangePassword(Dictionary<string, object> payload);
        Dictionary<string, object> ReenrollOwnerFace(Dictionary<string, object> payload);
        Dictionary<string, object> LockAllNow();
        Dictionary<string, object> CheckFaceSample(Dictionary<string, object> payload);
        Dictionary<string, object> ClearTheftPhotos();
        Dictionary<string, object> ClearAuditEvents();
        byte[] ReadTheftPhoto(string filename, out string contentType);
        bool VerifyToken(string bearerOrQuery);
    }

    public sealed class WinHttpDashboard : IDisposable
    {
        private readonly IWinDashboardDelegate delegateObj;
        private readonly string localSessionSecret;
        private TcpListener listener;
        private Thread acceptThread;
        private volatile bool running;

        public int Port { get; private set; }
        public string LocalSessionSecret { get { return localSessionSecret; } }

        public WinHttpDashboard(IWinDashboardDelegate del)
        {
            delegateObj = del;
            localSessionSecret = WinCryptoVault.GenerateHexToken(16);
        }

        public int Start(int preferredPort, bool allowLan)
        {
            Stop();
            IPAddress bindAddr = allowLan ? IPAddress.Any : IPAddress.Loopback;
            try
            {
                listener = new TcpListener(bindAddr, preferredPort);
                listener.Start();
            }
            catch
            {
                listener = new TcpListener(bindAddr, 0);
                listener.Start();
            }

            Port = ((IPEndPoint)listener.LocalEndpoint).Port;
            running = true;
            acceptThread = new Thread(AcceptLoop);
            acceptThread.IsBackground = true;
            acceptThread.Name = "AppLockWinHttp";
            acceptThread.Start();
            return Port;
        }

        public void Stop()
        {
            running = false;
            try { if (listener != null) listener.Stop(); } catch { }
            listener = null;
        }

        private void AcceptLoop()
        {
            while (running && listener != null)
            {
                try
                {
                    TcpClient client = listener.AcceptTcpClient();
                    ThreadPool.QueueUserWorkItem(delegate(object state)
                    {
                        HandleClient((TcpClient)state);
                    }, client);
                }
                catch
                {
                    if (!running) break;
                }
            }
        }

        private void HandleClient(TcpClient client)
        {
            using (client)
            {
                try
                {
                    client.ReceiveTimeout = 6000;
                    client.SendTimeout = 6000;
                    NetworkStream ns = client.GetStream();
                    string method, rawPath;
                    Dictionary<string, string> headers;
                    byte[] body;
                    if (!ReadHttpRequest(ns, out method, out rawPath, out headers, out body))
                    {
                        return;
                    }

                    string path = rawPath;
                    string queryStr = "";
                    int qIdx = rawPath.IndexOf('?');
                    if (qIdx >= 0)
                    {
                        path = rawPath.Substring(0, qIdx);
                        queryStr = rawPath.Substring(qIdx + 1);
                    }
                    Dictionary<string, string> query = ParseQueryString(queryStr);

                    bool isLoopback = IPAddress.IsLoopback(((IPEndPoint)client.Client.RemoteEndPoint).Address);
                    string reqSecret = headers.ContainsKey("x-applock-local") ? headers["x-applock-local"] : (query.ContainsKey("local") ? query["local"] : "");
                    bool hasLocalAuth = isLoopback && string.Equals(reqSecret, localSessionSecret, StringComparison.Ordinal);

                    string authToken = "";
                    if (headers.ContainsKey("authorization"))
                    {
                        string h = headers["authorization"];
                        if (h.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase))
                        {
                            authToken = h.Substring(7).Trim();
                        }
                    }
                    else if (query.ContainsKey("token"))
                    {
                        authToken = query["token"];
                    }

                    if (method == "GET" && (path == "/" || path == "/index.html" || path == "/unlock"))
                    {
                        string html = BuildWindowsWebUI(path == "/unlock", query);
                        WriteHttpResponse(ns, 200, "OK", "text/html; charset=utf-8", Encoding.UTF8.GetBytes(html));
                        return;
                    }

                    if (method == "GET" && path == "/api/health")
                    {
                        WriteJson(ns, 200, new Dictionary<string, object> { { "ok", true }, { "os", "windows" } });
                        return;
                    }

                    if (!hasLocalAuth && !delegateObj.VerifyToken(authToken))
                    {
                        WriteJson(ns, 401, new Dictionary<string, object> { { "ok", false }, { "error", "Unauthorized" } });
                        return;
                    }

                    Dictionary<string, object> jsonPayload = null;
                    if (body != null && body.Length > 0)
                    {
                        try
                        {
                            jsonPayload = WinCryptoVault.DeserializeJson<Dictionary<string, object>>(Encoding.UTF8.GetString(body));
                        }
                        catch
                        {
                        }
                    }
                    if (jsonPayload == null) jsonPayload = new Dictionary<string, object>();

                    if (method == "GET" && path == "/api/status")
                    {
                        WriteJson(ns, 200, delegateObj.GetDashboardSnapshot());
                        return;
                    }
                    if (method == "POST" && path == "/api/setup")
                    {
                        WriteJson(ns, 200, delegateObj.SetupVault(jsonPayload));
                        return;
                    }
                    if (method == "POST" && path == "/api/face/check")
                    {
                        WriteJson(ns, 200, delegateObj.CheckFaceSample(jsonPayload));
                        return;
                    }
                    if (method == "POST" && path == "/api/face/reenroll")
                    {
                        WriteJson(ns, 200, delegateObj.ReenrollOwnerFace(jsonPayload));
                        return;
                    }
                    if (method == "POST" && path == "/api/apps/toggle")
                    {
                        WriteJson(ns, 200, delegateObj.ToggleAppLock(jsonPayload));
                        return;
                    }
                    if (method == "POST" && path == "/api/apps/lock-batch")
                    {
                        WriteJson(ns, 200, delegateObj.LockAppsBatch(jsonPayload));
                        return;
                    }
                    if (method == "POST" && path == "/api/apps/unlock")
                    {
                        WriteJson(ns, 200, delegateObj.UnlockAppWithFaceOrPassword(jsonPayload));
                        return;
                    }
                    if (method == "POST" && path == "/api/apps/browse")
                    {
                        WriteJson(ns, 200, delegateObj.BrowseAndAddApp());
                        return;
                    }
                    if (method == "POST" && path == "/api/apps/add-path")
                    {
                        WriteJson(ns, 200, delegateObj.AddAppByPath(jsonPayload));
                        return;
                    }
                    if (method == "POST" && path == "/api/files/pick")
                    {
                        bool isDir = jsonPayload.ContainsKey("isDirectory") && Convert.ToBoolean(jsonPayload["isDirectory"]);
                        bool shortcut = !jsonPayload.ContainsKey("keepShortcut") || Convert.ToBoolean(jsonPayload["keepShortcut"]);
                        WriteJson(ns, 200, delegateObj.PickAndLockFileOrFolder(isDir, shortcut));
                        return;
                    }
                    if (method == "POST" && path == "/api/files/add-paths")
                    {
                        WriteJson(ns, 200, delegateObj.LockFilesByPaths(jsonPayload));
                        return;
                    }
                    if (method == "POST" && path.StartsWith("/api/files/unlock/"))
                    {
                        string id = path.Substring("/api/files/unlock/".Length);
                        WriteJson(ns, 200, delegateObj.UnlockFile(id, jsonPayload));
                        return;
                    }
                    if (method == "POST" && path.StartsWith("/api/files/lock/"))
                    {
                        string id = path.Substring("/api/files/lock/".Length);
                        WriteJson(ns, 200, delegateObj.RelockFile(id));
                        return;
                    }
                    if (method == "POST" && path.StartsWith("/api/files/restore/"))
                    {
                        string id = path.Substring("/api/files/restore/".Length);
                        WriteJson(ns, 200, delegateObj.RestoreFilePermanently(id));
                        return;
                    }
                    if (method == "POST" && path == "/api/lock-all")
                    {
                        WriteJson(ns, 200, delegateObj.LockAllNow());
                        return;
                    }
                    if (method == "POST" && path == "/api/settings")
                    {
                        WriteJson(ns, 200, delegateObj.UpdateSettings(jsonPayload));
                        return;
                    }
                    if (method == "POST" && path == "/api/password/change")
                    {
                        WriteJson(ns, 200, delegateObj.ChangePassword(jsonPayload));
                        return;
                    }
                    if (method == "POST" && path == "/api/theft/clear")
                    {
                        WriteJson(ns, 200, delegateObj.ClearTheftPhotos());
                        return;
                    }
                    if (method == "POST" && path == "/api/events/clear")
                    {
                        WriteJson(ns, 200, delegateObj.ClearAuditEvents());
                        return;
                    }
                    if (method == "GET" && path.StartsWith("/api/theft/photo/"))
                    {
                        string name = Uri.UnescapeDataString(path.Substring("/api/theft/photo/".Length));
                        string ctype;
                        byte[] img = delegateObj.ReadTheftPhoto(name, out ctype);
                        if (img == null)
                        {
                            WriteJson(ns, 404, new Dictionary<string, object> { { "error", "Not found" } });
                        }
                        else
                        {
                            WriteHttpResponse(ns, 200, "OK", ctype, img);
                        }
                        return;
                    }

                    WriteJson(ns, 404, new Dictionary<string, object> { { "error", "Not found" } });
                }
                catch (Exception ex)
                {
                    try
                    {
                        NetworkStream errNs = client.GetStream();
                        WriteJson(errNs, 400, new Dictionary<string, object> { { "ok", false }, { "error", ex.Message } });
                    }
                    catch { }
                }
            }
        }

        private static bool ReadHttpRequest(
            NetworkStream ns,
            out string method,
            out string rawPath,
            out Dictionary<string, string> headers,
            out byte[] body)
        {
            method = "";
            rawPath = "/";
            headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            body = new byte[0];

            var rawBuf = new MemoryStream();
            byte[] chunk = new byte[4096];
            int headerEnd = -1;
            while (headerEnd < 0 && rawBuf.Length < 65536)
            {
                int read = ns.Read(chunk, 0, chunk.Length);
                if (read <= 0) return false;
                rawBuf.Write(chunk, 0, read);
                byte[] cur = rawBuf.ToArray();
                headerEnd = FindHeaderEnd(cur);
                if (headerEnd >= 0) break;
            }
            if (headerEnd < 0) return false;

            byte[] all = rawBuf.ToArray();
            string headerText = Encoding.ASCII.GetString(all, 0, headerEnd);
            string[] lines = headerText.Split(new string[] { "\r\n" }, StringSplitOptions.None);
            if (lines.Length == 0) return false;

            string[] reqParts = lines[0].Split(' ');
            if (reqParts.Length < 2) return false;
            method = reqParts[0].ToUpperInvariant();
            rawPath = reqParts[1];

            int contentLen = 0;
            for (int i = 1; i < lines.Length; i++)
            {
                int colon = lines[i].IndexOf(':');
                if (colon <= 0) continue;
                string k = lines[i].Substring(0, colon).Trim();
                string v = lines[i].Substring(colon + 1).Trim();
                headers[k] = v;
                if (k.Equals("Content-Length", StringComparison.OrdinalIgnoreCase))
                {
                    int parsed;
                    if (int.TryParse(v, out parsed)) contentLen = parsed;
                }
            }

            if (contentLen > 6 * 1024 * 1024) return false;
            int bodyStart = headerEnd + 4;
            int already = Math.Max(0, all.Length - bodyStart);
            if (contentLen > 0)
            {
                body = new byte[contentLen];
                int copyNow = Math.Min(already, contentLen);
                if (copyNow > 0) Buffer.BlockCopy(all, bodyStart, body, 0, copyNow);
                int totalRead = copyNow;
                while (totalRead < contentLen)
                {
                    int r = ns.Read(body, totalRead, contentLen - totalRead);
                    if (r <= 0) break;
                    totalRead += r;
                }
            }
            return true;
        }

        private static int FindHeaderEnd(byte[] buf)
        {
            for (int i = 0; i <= buf.Length - 4; i++)
            {
                if (buf[i] == 13 && buf[i + 1] == 10 && buf[i + 2] == 13 && buf[i + 3] == 10)
                {
                    return i;
                }
            }
            return -1;
        }

        private static Dictionary<string, string> ParseQueryString(string query)
        {
            var dict = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            if (string.IsNullOrEmpty(query)) return dict;
            string[] pairs = query.Split('&');
            for (int i = 0; i < pairs.Length; i++)
            {
                int eq = pairs[i].IndexOf('=');
                if (eq > 0)
                {
                    string k = Uri.UnescapeDataString(pairs[i].Substring(0, eq).Replace('+', ' '));
                    string v = Uri.UnescapeDataString(pairs[i].Substring(eq + 1).Replace('+', ' '));
                    dict[k] = v;
                }
            }
            return dict;
        }

        private static void WriteJson(NetworkStream ns, int status, object data)
        {
            byte[] bytes = Encoding.UTF8.GetBytes(WinCryptoVault.SerializeJson(data));
            WriteHttpResponse(ns, status, status == 200 ? "OK" : "Error", "application/json; charset=utf-8", bytes);
        }

        private static void WriteHttpResponse(NetworkStream ns, int status, string text, string contentType, byte[] body)
        {
            string header = string.Format(
                "HTTP/1.1 {0} {1}\r\nContent-Type: {2}\r\nContent-Length: {3}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
                status,
                text,
                contentType,
                body.Length
            );
            byte[] hBytes = Encoding.ASCII.GetBytes(header);
            ns.Write(hBytes, 0, hBytes.Length);
            if (body.Length > 0) ns.Write(body, 0, body.Length);
        }

        private string BuildWindowsWebUI(bool unlockMode, Dictionary<string, string> query)
        {
            string targetId = query.ContainsKey("targetId") ? query["targetId"] : "";
            string targetKind = query.ContainsKey("kind") ? query["kind"] : "app";
            string targetName = query.ContainsKey("name") ? query["name"] : "Protected Item";

            string html = WindowsDashboardHtmlTemplate;
            html = html.Replace("__LOCAL_SECRET__", EscapeJs(localSessionSecret));
            html = html.Replace("__UNLOCK_MODE__", unlockMode ? "true" : "false");
            html = html.Replace("__TARGET_ID__", EscapeJs(targetId));
            html = html.Replace("__TARGET_KIND__", EscapeJs(targetKind));
            html = html.Replace("__TARGET_NAME__", EscapeJs(targetName));
            return html;
        }

        private static string EscapeJs(string s)
        {
            if (string.IsNullOrEmpty(s)) return "";
            return s.Replace("\\", "\\\\").Replace("\"", "\\\"").Replace("<", "").Replace(">", "");
        }

        private const string WindowsDashboardHtmlTemplate = @"<!doctype html>
<html lang=""en"">
<head>
<meta charset=""utf-8"" />
<meta name=""viewport"" content=""width=device-width,initial-scale=1"" />
<title>AppLock for Windows</title>
<style>
  :root { color-scheme: dark; }
  * { box-sizing: border-box; }
  body { margin:0; font-family:'Segoe UI',system-ui,sans-serif; background:#0b1220; color:#e2e8f0; }
  .shell { max-width:1180px; margin:0 auto; padding:20px; }
  .topbar { display:flex; flex-wrap:wrap; align-items:center; justify-content:space-between; gap:12px; margin-bottom:18px; }
  .brand { font-size:22px; font-weight:700; display:flex; align-items:center; gap:10px; }
  .sub { font-size:12px; color:#94a3b8; }
  .btn { border:0; border-radius:10px; padding:10px 15px; font-weight:600; cursor:pointer; font-size:13px; transition:opacity .15s; }
  .btn:hover { opacity:0.92; }
  .btn:disabled { opacity:0.45; cursor:not-allowed; }
  .btn-blue { background:#2563eb; color:#fff; }
  .btn-red { background:#dc2626; color:#fff; }
  .btn-green { background:#16a34a; color:#fff; }
  .btn-slate { background:#1e293b; color:#cbd5e1; border:1px solid #334155; }
  .grid-stats { display:grid; grid-template-columns:repeat(4,minmax(0,1fr)); gap:12px; margin-bottom:16px; }
  @media (max-width:760px) { .grid-stats { grid-template-columns:repeat(2,minmax(0,1fr)); } }
  .card { background:#111c33; border:1px solid #1e293b; border-radius:14px; padding:14px; }
  .metric { font-size:26px; font-weight:700; margin-top:4px; }
  .tabs { display:flex; gap:8px; flex-wrap:wrap; margin-bottom:16px; }
  .tab { background:#111c33; color:#94a3b8; border:1px solid #1e293b; border-radius:10px; padding:9px 14px; font-weight:600; cursor:pointer; }
  .tab.active { background:#2563eb; color:#fff; border-color:#2563eb; }
  .grid-cards { display:grid; grid-template-columns:repeat(2,minmax(0,1fr)); gap:10px; }
  @media (max-width:780px) { .grid-cards { grid-template-columns:1fr; } }
  .row { display:flex; align-items:center; justify-content:space-between; gap:10px; background:#111c33; border:1px solid #1e293b; border-radius:12px; padding:12px 14px; }
  .badge { display:inline-block; font-size:11px; font-weight:600; padding:3px 9px; border-radius:999px; margin-top:4px; }
  .b-lock { background:rgba(34,197,94,.18); color:#4ade80; }
  .b-open { background:rgba(249,115,22,.20); color:#fb923c; }
  input, select { width:100%; padding:10px 12px; border-radius:10px; border:1px solid #334155; background:#0f172a; color:#fff; margin-bottom:10px; font-size:14px; }
  video { width:100%; max-height:340px; border-radius:12px; background:#000; transform:scaleX(-1); object-fit:cover; }
  .modal { position:fixed; inset:0; background:rgba(0,0,0,.78); display:none; align-items:center; justify-content:center; padding:16px; z-index:99; }
  .modal-card { background:#111c33; border:1px solid #334155; border-radius:16px; padding:20px; width:100%; max-width:480px; }
  .photos { display:grid; grid-template-columns:repeat(auto-fill,minmax(200px,1fr)); gap:12px; }
  .photo-card { background:#111c33; border:1px solid #7f1d1d; border-radius:12px; overflow:hidden; }
  .photo-card img { width:100%; height:150px; object-fit:cover; display:block; }
</style>
</head>
<body>
<div class=""shell"">
  <div id=""unlockPage"" style=""display:none;max-width:480px;margin:20px auto;"">
    <div class=""card"">
      <h2 id=""unlockTitle"" style=""margin-top:0;"">Unlock Protected Item</h2>
      <div class=""sub"" style=""margin-bottom:12px;"">Owner Face Recognition (mandatory when camera present) or AppLock Password (separate from Windows PIN).</div>
      <div id=""uFaceBox"">
        <video id=""uVideo"" autoplay playsinline muted style=""margin-bottom:10px;""></video>
        <div style=""display:flex;gap:8px;margin-bottom:10px;"">
          <button class=""btn btn-blue"" style=""flex:1;"" onclick=""verifyUnlockCam()"">Verify Owner Face</button>
        </div>
      </div>
      <div id=""uStatus"" class=""sub"" style=""margin-bottom:10px;color:#93c5fd;"">Detecting camera...</div>
      <div style=""border-top:1px solid #1e293b;padding-top:12px;"">
        <input id=""uPass"" type=""password"" placeholder=""Enter AppLock Password / PIN"" onkeydown=""if(event.key==='Enter')submitUnlockPassword()"" />
        <button class=""btn btn-slate"" style=""width:100%;"" onclick=""submitUnlockPassword()"">Unlock with Password</button>
      </div>
    </div>
  </div>

  <div id=""setupView"" style=""display:none;max-width:660px;margin:10px auto;"">
    <div class=""card"">
      <h2 style=""margin-top:0;"">Set Up AppLock for Windows</h2>
      <div class=""sub"" style=""margin-bottom:12px;"">Protects your Windows apps, files &amp; folders with AES-256 DPAPI encryption + Owner Face Recognition when a camera is connected.</div>
      <div id=""sCamBanner"" class=""sub"" style=""margin-bottom:12px;padding:10px 12px;border-radius:10px;background:#0f172a;border:1px solid #334155;"">Checking computer camera facility...</div>
      <label class=""sub"">Owner Name</label>
      <input id=""sOwner"" placeholder=""Your Name"" oninput=""updateSetupUi()"" />
      <label class=""sub"">AppLock Password / PIN (separate from Windows Sign-In)</label>
      <input id=""sPwd"" type=""password"" placeholder=""Min 4 characters"" oninput=""updateSetupUi()"" />
      <label class=""sub"">Master Recovery Passphrase</label>
      <input id=""sRec"" type=""password"" placeholder=""Min 8 characters"" oninput=""updateSetupUi()"" />
      <div id=""sFaceSection"">
        <div class=""sub"" style=""margin:8px 0;color:#93c5fd;"">Step 2: Capture 3 Owner Face Angles (<span id=""poseCount"">0</span>/3 captured)</div>
        <video id=""sVideo"" autoplay playsinline muted style=""margin-bottom:10px;""></video>
        <div id=""sFaceHint"" class=""sub"" style=""margin-bottom:10px;"">Allow camera permission to enroll your face.</div>
      </div>
      <div style=""display:flex;gap:8px;flex-wrap:wrap;"">
        <button id=""btnCapturePose"" class=""btn btn-slate"" onclick=""captureSetupSample()"">Capture Face Sample</button>
        <button id=""btnCompleteSetup"" class=""btn btn-blue"" disabled onclick=""completeSetup()"">Finish Setup &amp; Launch Guard</button>
      </div>
      <div id=""sErr"" class=""sub"" style=""color:#f87171;margin-top:10px;""></div>
    </div>
  </div>

  <div id=""dashView"" style=""display:none;"">
    <div class=""topbar"">
      <div>
        <div class=""brand"">AppLock for Windows <span class=""badge b-lock"" id=""pcBadge"">Protected</span></div>
        <div id=""pcMeta"" class=""sub"">Loading Windows vault...</div>
      </div>
      <div style=""display:flex;gap:8px;flex-wrap:wrap;"">
        <button class=""btn btn-red"" onclick=""lockAll()"">Lock All Running Now</button>
        <button class=""btn btn-slate"" onclick=""refreshState()"">Refresh</button>
      </div>
    </div>

    <div class=""grid-stats"">
      <div class=""card""><div class=""sub"">Locked Apps</div><div id=""mApps"" class=""metric"">0</div></div>
      <div class=""card""><div class=""sub"">Locked Files/Folders</div><div id=""mFiles"" class=""metric"">0</div></div>
      <div class=""card""><div class=""sub"">Unlocked Running</div><div id=""mOpen"" class=""metric"" style=""color:#fb923c;"">0</div></div>
      <div class=""card""><div class=""sub"">Theft Photos</div><div id=""mTheft"" class=""metric"" style=""color:#f87171;"">0</div></div>
    </div>

    <div id=""camRequiredBanner"" class=""card"" style=""display:none;border-color:#d97706;background:rgba(217,119,6,0.14);margin-bottom:14px;"">
      <div style=""display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap;"">
        <div>
          <div style=""font-weight:700;color:#fbbf24;"">Camera Detected — Mandatory Face Enrollment Required</div>
          <div class=""sub"">A camera is available on this computer. Capture 3 face angles to activate mandatory biometric protection.</div>
        </div>
        <button class=""btn btn-blue"" onclick=""openReenroll()"">Enroll Owner Face Now</button>
      </div>
    </div>

    <div class=""tabs"">
      <button class=""tab active"" id=""tabApps"" onclick=""setTab('apps')"">Windows Apps</button>
      <button class=""tab"" id=""tabFiles"" onclick=""setTab('files')"">Files &amp; Folders</button>
      <button class=""tab"" id=""tabTheft"" onclick=""setTab('theft')"">Theft Photos</button>
      <button class=""tab"" id=""tabEvents"" onclick=""setTab('events')"">Activity Log</button>
      <button class=""tab"" id=""tabSettings"" onclick=""setTab('settings')"">Security &amp; Settings</button>
    </div>

    <div id=""paneApps"">
      <div style=""display:flex;gap:8px;margin-bottom:12px;flex-wrap:wrap;"">
        <button class=""btn btn-blue"" style=""white-space:nowrap;"" onclick=""openAddAppsModal()"">+ Add Apps</button>
        <input id=""appSearch"" style=""margin:0;flex:1;min-width:200px;"" placeholder=""Search locked apps..."" oninput=""renderApps()"" />
      </div>
      <div id=""appsGrid"" class=""grid-cards""></div>
    </div>

    <div id=""paneFiles"" style=""display:none;"">
      <div style=""display:flex;gap:8px;margin-bottom:12px;flex-wrap:wrap;align-items:center;"">
        <button class=""btn btn-blue"" onclick=""openAddFilesModal()"">+ Add Files / Folders</button>
        <input id=""fileSearch"" style=""margin:0;flex:1;min-width:180px;"" placeholder=""Search locked files &amp; folders..."" oninput=""renderFiles()"" />
      </div>
      <div id=""filesGrid"" class=""grid-cards""></div>
    </div>

    <div id=""paneTheft"" style=""display:none;"">
      <div style=""display:flex;justify-content:space-between;align-items:center;margin-bottom:12px;"">
        <div id=""theftDirLabel"" class=""sub"">Theft folder</div>
        <button class=""btn btn-slate"" onclick=""clearTheft()"">Clear Photos</button>
      </div>
      <div id=""theftGrid"" class=""photos""></div>
    </div>

    <div id=""paneEvents"" style=""display:none;"">
      <div style=""display:flex;justify-content:flex-end;margin-bottom:10px;"">
        <button class=""btn btn-slate"" onclick=""clearEvents()"">Clear Activity</button>
      </div>
      <div id=""eventsList"" style=""display:flex;flex-direction:column;gap:8px;""></div>
    </div>

    <div id=""paneSettings"" style=""display:none;"">
      <div class=""card"" style=""max-width:620px;"">
        <h3 style=""margin-top:0;"">Security &amp; Protection Settings</h3>
        <div id=""setCamNote"" class=""sub"" style=""margin-bottom:10px;color:#93c5fd;"">Checking camera status...</div>
        <label style=""display:flex;gap:8px;align-items:center;margin-bottom:10px;""><input type=""checkbox"" id=""setFace"" style=""width:auto;margin:0;""/> Enable Owner Face Unlock</label>
        <label style=""display:flex;gap:8px;align-items:center;margin-bottom:10px;""><input type=""checkbox"" id=""setPwd"" style=""width:auto;margin:0;""/> Enable AppLock Password Unlock</label>
        <label style=""display:flex;gap:8px;align-items:center;margin-bottom:10px;""><input type=""checkbox"" id=""setQuit"" style=""width:auto;margin:0;""/> Auto re-lock when closed</label>
        <label style=""display:flex;gap:8px;align-items:center;margin-bottom:10px;""><input type=""checkbox"" id=""setWinLock"" style=""width:auto;margin:0;""/> Auto re-lock on Windows Lock (Win+L)</label>
        <label style=""display:flex;gap:8px;align-items:center;margin-bottom:14px;""><input type=""checkbox"" id=""setTheft"" style=""width:auto;margin:0;""/> Capture intruder photos to theft folder</label>
        <div style=""display:flex;gap:8px;flex-wrap:wrap;margin-bottom:16px;"">
          <button class=""btn btn-blue"" onclick=""saveSettings()"">Save Settings</button>
          <button class=""btn btn-slate"" onclick=""openReenroll()"">Re-Enroll Owner Face</button>
        </div>
        <div style=""border-top:1px solid #1e293b;padding-top:12px;"">
          <div class=""sub"" style=""margin-bottom:6px;"">Change AppLock Password / PIN</div>
          <input id=""newPwd"" type=""password"" placeholder=""New password (min 4 characters)"" />
          <button class=""btn btn-slate"" onclick=""changePwd()"">Update Password</button>
        </div>
      </div>
    </div>
  </div>
</div>

<div id=""addAppsModal"" class=""modal"">
  <div class=""modal-card"" style=""max-width:640px;"">
    <div style=""display:flex;justify-content:space-between;align-items:center;gap:8px;margin-bottom:10px;"">
      <div>
        <h3 style=""margin:0;"">Add Apps to Lock</h3>
        <div class=""sub"">Select only the specific PC apps you want to lock, or browse elsewhere on disk.</div>
      </div>
      <button class=""btn btn-slate"" onclick=""browseAppFromModal()"">Browse (.exe / .lnk)...</button>
    </div>
    <input id=""pickAppSearch"" placeholder=""Search installed or running PC apps..."" oninput=""renderAddAppsPicker()"" />
    <div id=""pickAppsList"" style=""max-height:280px;overflow-y:auto;display:flex;flex-direction:column;gap:6px;margin-bottom:10px;""></div>
    <div style=""display:flex;gap:8px;margin-bottom:12px;"">
      <input id=""customAppPath"" style=""margin:0;flex:1;"" placeholder=""Or paste full .exe / .lnk path..."" onkeydown=""if(event.key==='Enter')addAppByPath()"" />
      <button class=""btn btn-slate"" onclick=""addAppByPath()"">Add Path</button>
    </div>
    <div style=""display:flex;justify-content:space-between;align-items:center;gap:8px;border-top:1px solid #1e293b;padding-top:10px;"">
      <span id=""pickAppsCount"" class=""sub"">0 selected</span>
      <div style=""display:flex;gap:8px;"">
        <button class=""btn btn-slate"" onclick=""closeAddAppsModal()"">Cancel</button>
        <button id=""btnLockSelectedApps"" class=""btn btn-blue"" disabled onclick=""lockSelectedApps()"">Add &amp; Lock (0)</button>
      </div>
    </div>
  </div>
</div>

<div id=""addFilesModal"" class=""modal"">
  <div class=""modal-card"" style=""max-width:560px;"">
    <h3 style=""margin-top:0;"">Add Files &amp; Folders to Lock</h3>
    <div class=""sub"" style=""margin-bottom:12px;"">Choose the specific files or folders from your PC that you want to encrypt and lock.</div>
    <label class=""sub"">Lock Mode</label>
    <select id=""fileMode"">
      <option value=""1"">AES-256 + .applock Shortcut</option>
      <option value=""0"">AES-256 Hide in Vault</option>
    </select>
    <div style=""display:flex;gap:8px;flex-wrap:wrap;margin-bottom:12px;"">
      <button class=""btn btn-blue"" style=""flex:1;"" onclick=""pickFileFromModal(false)"">Choose Files from PC...</button>
      <button class=""btn btn-blue"" style=""flex:1;"" onclick=""pickFileFromModal(true)"">Choose Folder from PC...</button>
    </div>
    <div style=""border-top:1px solid #1e293b;padding-top:10px;"">
      <label class=""sub"">Or paste file / folder path(s) separated by ;</label>
      <div style=""display:flex;gap:8px;"">
        <input id=""customFilePath"" style=""margin:0;flex:1;"" placeholder=""C:\Path\To\FileOrFolder"" onkeydown=""if(event.key==='Enter')addFilesByPath()"" />
        <button class=""btn btn-slate"" onclick=""addFilesByPath()"">Lock Path</button>
      </div>
    </div>
    <div style=""display:flex;justify-content:flex-end;margin-top:12px;"">
      <button class=""btn btn-slate"" onclick=""closeAddFilesModal()"">Close</button>
    </div>
  </div>
</div>

<div id=""faceModal"" class=""modal"">
  <div class=""modal-card"">
    <h3 id=""fmTitle"" style=""margin-top:0;"">Verify Owner Identity</h3>
    <video id=""fmVideo"" autoplay playsinline muted style=""margin-bottom:10px;""></video>
    <div id=""fmHint"" class=""sub"" style=""margin-bottom:10px;color:#93c5fd;"">Center your face in front of camera</div>
    <div id=""fmActions"" style=""display:flex;gap:8px;flex-wrap:wrap;margin-bottom:10px;""></div>
    <div id=""fmPwdWrap"" style=""border-top:1px solid #1e293b;padding-top:10px;"">
      <input id=""fmPwd"" type=""password"" placeholder=""Or enter AppLock Password / PIN"" onkeydown=""if(event.key==='Enter')submitModalPwd()"" />
      <div style=""display:flex;gap:8px;"">
        <button class=""btn btn-slate"" style=""flex:1;"" onclick=""submitModalPwd()"">Unlock with Password</button>
        <button class=""btn btn-slate"" onclick=""closeFaceModal()"">Cancel</button>
      </div>
    </div>
  </div>
</div>

<script>
const LOCAL_SECRET = ""__LOCAL_SECRET__"";
const IS_UNLOCK_PAGE = __UNLOCK_MODE__;
const PAGE_TARGET_ID = ""__TARGET_ID__"";
const PAGE_TARGET_KIND = ""__TARGET_KIND__"";
const PAGE_TARGET_NAME = ""__TARGET_NAME__"";
let latest = null;
let setupPoses = [];
let activeModalCtx = null;
let activeStream = null;
let detectedCamera = null;
const POSE_LABELS = ['Center', 'Slight Left', 'Slight Right'];

async function detectCameraHardware() {
  if (!navigator.mediaDevices || !navigator.mediaDevices.enumerateDevices) {
    detectedCamera = false;
    return false;
  }
  try {
    const devices = await navigator.mediaDevices.enumerateDevices();
    detectedCamera = devices.some(d => d.kind === 'videoinput');
    return detectedCamera;
  } catch (e) {
    detectedCamera = false;
    return false;
  }
}

if (navigator.mediaDevices && navigator.mediaDevices.addEventListener) {
  navigator.mediaDevices.addEventListener('devicechange', async () => {
    await detectCameraHardware();
    if (latest && !latest.initialized) updateSetupUi();
    else if (latest && latest.initialized) refreshState();
  });
}

function updateSetupUi() {
  const banner = document.getElementById('sCamBanner');
  const faceSection = document.getElementById('sFaceSection');
  const btnCapture = document.getElementById('btnCapturePose');
  const btnComplete = document.getElementById('btnCompleteSetup');
  const pwd = (document.getElementById('sPwd').value || '');
  const rec = (document.getElementById('sRec').value || '');
  const credsReady = pwd.length >= 4 && rec.length >= 8;

  if (detectedCamera === false) {
    banner.style.borderColor = '#d97706';
    banner.style.color = '#fbbf24';
    banner.textContent = 'No Camera Detected — Face Recognition is optional on this computer. You can finish setup using AppLock Password / PIN.';
    faceSection.style.display = 'none';
    btnCapture.style.display = 'none';
    btnComplete.textContent = 'Finish Setup (Password Only)';
    btnComplete.disabled = !credsReady;
  } else {
    banner.style.borderColor = '#2563eb';
    banner.style.color = '#93c5fd';
    banner.textContent = 'Camera Detected — Enrolling 3 Owner Face Angles is mandatory alongside your Password / PIN.';
    faceSection.style.display = 'block';
    btnCapture.style.display = 'inline-block';
    btnComplete.textContent = 'Finish Setup & Launch Guard';
    btnComplete.disabled = setupPoses.length < 3 || !credsReady;
  }
}

async function api(path, bodyObj) {
  const opts = { headers: { 'X-AppLock-Local': LOCAL_SECRET } };
  if (bodyObj !== undefined) {
    opts.method = 'POST';
    opts.headers['Content-Type'] = 'application/json';
    opts.body = JSON.stringify(bodyObj);
  }
  const res = await fetch(path, opts);
  const data = await res.json();
  if (data && data.ok === false && data.error) throw new Error(data.error);
  return data;
}

function captureFrame(videoEl) {
  if (!videoEl || !videoEl.videoWidth) return null;
  const c = document.createElement('canvas');
  const sc = Math.min(1, 640 / videoEl.videoWidth);
  c.width = Math.round(videoEl.videoWidth * sc);
  c.height = Math.round(videoEl.videoHeight * sc);
  c.getContext('2d').drawImage(videoEl, 0, 0, c.width, c.height);
  return c.toDataURL('image/jpeg', 0.88).split(',')[1];
}

async function startCam(videoEl, hintEl) {
  stopCam();
  const hasCam = await detectCameraHardware();
  if (!hasCam) {
    if (hintEl) hintEl.textContent = 'No camera detected on this computer — use AppLock Password below.';
    return false;
  }
  try {
    activeStream = await navigator.mediaDevices.getUserMedia({ video: { facingMode: 'user' } });
    videoEl.srcObject = activeStream;
    detectedCamera = true;
    if (hintEl) hintEl.textContent = 'Camera ready. Look directly at camera.';
    return true;
  } catch (e) {
    const errName = e && e.name ? e.name : '';
    if (errName === 'NotFoundError' || errName === 'DevicesNotFoundError') {
      detectedCamera = false;
      if (hintEl) hintEl.textContent = 'No camera hardware detected — Face Recognition optional (Password mode).';
      updateSetupUi();
      return false;
    }
    if (hintEl) hintEl.textContent = 'Camera detected — allow camera permission in browser for Face Recognition (' + e.message + ').';
    return false;
  }
}
function stopCam() {
  if (activeStream) { activeStream.getTracks().forEach(t => t.stop()); activeStream = null; }
}

async function captureSetupSample() {
  const b64 = captureFrame(document.getElementById('sVideo'));
  if (!b64) { document.getElementById('sErr').textContent = 'Camera not ready yet.'; return; }
  const chk = await api('/api/face/check', { faceImageBase64: b64 });
  if (!chk.detected) { document.getElementById('sErr').textContent = chk.hint || 'No clear face detected.'; return; }
  const label = POSE_LABELS[setupPoses.length] || ('Pose ' + (setupPoses.length + 1));
  setupPoses.push({ poseLabel: label, faceImageBase64: b64 });
  document.getElementById('poseCount').textContent = String(setupPoses.length);
  document.getElementById('sFaceHint').textContent = setupPoses.length >= 3 ? 'All 3 poses captured! Click Finish Setup.' : ('Captured ' + label + '. Next: ' + POSE_LABELS[setupPoses.length]);
  updateSetupUi();
}

async function completeSetup() {
  try {
    const hasCam = detectedCamera === true;
    if (hasCam && setupPoses.length < 3) {
      document.getElementById('sErr').textContent = 'Camera detected: please capture all 3 owner face angles first.';
      return;
    }
    await api('/api/setup', {
      ownerName: document.getElementById('sOwner').value,
      password: document.getElementById('sPwd').value,
      recoveryPassphrase: document.getElementById('sRec').value,
      cameraAvailable: hasCam,
      samples: hasCam ? setupPoses : []
    });
    stopCam();
    refreshState();
  } catch (e) {
    document.getElementById('sErr').textContent = e.message;
  }
}

function setTab(t) {
  ['Apps','Files','Theft','Events','Settings'].forEach(k => {
    document.getElementById('pane' + k).style.display = (k.toLowerCase() === t) ? 'block' : 'none';
    document.getElementById('tab' + k).classList.toggle('active', k.toLowerCase() === t);
  });
}

let renderedApps = [];
let renderedFiles = [];
let selectedPickerKeys = {};
function renderApps() {
  if (!latest) return;
  const q = (document.getElementById('appSearch').value || '').toLowerCase();
  const protectedApps = (latest.apps || []).filter(a => a.isProtected);
  renderedApps = protectedApps.filter(a =>
    (a.displayName || '').toLowerCase().includes(q) ||
    (a.executablePath || '').toLowerCase().includes(q)
  );
  if (protectedApps.length === 0) {
    document.getElementById('appsGrid').innerHTML = `<div class=""card"" style=""grid-column:1/-1;text-align:center;padding:28px;""><div style=""font-size:16px;font-weight:700;margin-bottom:6px;"">No Locked Apps Yet</div><div class=""sub"" style=""margin-bottom:14px;"">Click + Add Apps to view installed or running PC apps and choose only the ones you want to lock.</div><button class=""btn btn-blue"" onclick=""openAddAppsModal()"">+ Add Apps</button></div>`;
    return;
  }
  document.getElementById('appsGrid').innerHTML = renderedApps.length ? renderedApps.map((a, idx) => {
    const locked = a.state === 'locked';
    const badge = locked ? '<span class=""badge b-lock"">Locked</span>' : '<span class=""badge b-open"">Unlocked</span>';
    const btn = locked
      ? `<button class=""btn btn-blue"" onclick=""unlockAppAt(${idx})"">Unlock</button> <button class=""btn btn-slate"" onclick=""toggleAppAt(${idx}, false)"">Remove</button>`
      : `<button class=""btn btn-red"" onclick=""toggleAppAt(${idx}, true)"">Re-Lock</button> <button class=""btn btn-slate"" onclick=""toggleAppAt(${idx}, false)"">Remove</button>`;
    return `<div class=""row""><div><div style=""font-weight:600;"">${escHtml(a.displayName)}</div><div class=""sub"">${escHtml(a.executablePath || a.processName)}</div>${badge}</div><div style=""display:flex;gap:6px;"">${btn}</div></div>`;
  }).join('') : '<div class=""sub"">No matching locked apps.</div>';
}

function renderFiles() {
  if (!latest) return;
  const allFiles = latest.files || [];
  const q = (document.getElementById('fileSearch').value || '').toLowerCase();
  renderedFiles = allFiles.filter(f =>
    (f.displayName || '').toLowerCase().includes(q) ||
    (f.originalPath || '').toLowerCase().includes(q)
  );
  if (allFiles.length === 0) {
    document.getElementById('filesGrid').innerHTML = `<div class=""card"" style=""grid-column:1/-1;text-align:center;padding:28px;""><div style=""font-size:16px;font-weight:700;margin-bottom:6px;"">No Locked Files or Folders Yet</div><div class=""sub"" style=""margin-bottom:14px;"">Click + Add Files / Folders to choose only the files or folders you want to encrypt and lock.</div><button class=""btn btn-blue"" onclick=""openAddFilesModal()"">+ Add Files / Folders</button></div>`;
    return;
  }
  document.getElementById('filesGrid').innerHTML = renderedFiles.length ? renderedFiles.map((f, idx) => {
    const locked = f.state === 'locked';
    const badge = locked ? '<span class=""badge b-lock"">AES-256 Locked</span>' : '<span class=""badge b-open"">Unlocked</span>';
    const btns = locked
      ? `<button class=""btn btn-blue"" onclick=""unlockFileAt(${idx})"">Unlock</button> <button class=""btn btn-slate"" onclick=""restoreFileAt(${idx})"">Restore</button>`
      : `<button class=""btn btn-red"" onclick=""lockFileAt(${idx})"">Re-Lock</button>`;
    return `<div class=""row""><div><div style=""font-weight:600;"">${f.isDirectory ? '[Folder] ' : '[File] '}${escHtml(f.displayName)}</div><div class=""sub"">${escHtml(f.originalPath)}</div>${badge}</div><div style=""display:flex;gap:6px;"">${btns}</div></div>`;
  }).join('') : '<div class=""sub"">No matching locked files or folders.</div>';
}

function openAddAppsModal() {
  selectedPickerKeys = {};
  document.getElementById('pickAppSearch').value = '';
  document.getElementById('addAppsModal').style.display = 'flex';
  renderAddAppsPicker();
}
function closeAddAppsModal() {
  document.getElementById('addAppsModal').style.display = 'none';
  selectedPickerKeys = {};
}
function togglePickerKey(key) {
  if (selectedPickerKeys[key]) delete selectedPickerKeys[key];
  else selectedPickerKeys[key] = true;
  renderAddAppsPicker();
}
function renderAddAppsPicker() {
  const pool = (latest && latest.availableApps) ? latest.availableApps : [];
  const q = (document.getElementById('pickAppSearch').value || '').toLowerCase();
  const filtered = pool.filter(a =>
    (a.displayName || '').toLowerCase().includes(q) ||
    (a.executablePath || '').toLowerCase().includes(q) ||
    (a.processName || '').toLowerCase().includes(q)
  );
  const selCount = Object.keys(selectedPickerKeys).length;
  document.getElementById('pickAppsCount').textContent = selCount + ' selected';
  const btn = document.getElementById('btnLockSelectedApps');
  btn.textContent = 'Add & Lock (' + selCount + ')';
  btn.disabled = selCount === 0;
  document.getElementById('pickAppsList').innerHTML = filtered.length ? filtered.map(a => {
    const key = String(a.processName || a.displayName || '');
    const checked = !!selectedPickerKeys[key];
    return `<label class=""row"" style=""cursor:pointer;""><div style=""display:flex;align-items:center;gap:10px;""><input type=""checkbox"" ${checked ? 'checked' : ''} onchange=""togglePickerKey('${escAttr(key)}')"" style=""width:auto;margin:0;"" /><div><div style=""font-weight:600;"">${escHtml(a.displayName)}</div><div class=""sub"">${escHtml(a.executablePath || a.processName)}</div></div></div></label>`;
  }).join('') : '<div class=""sub"">No matching unlocked apps found. Use Browse (.exe / .lnk) above.</div>';
}
function escAttr(s) {
  return String(s || '').replace(/\\/g,'\\\\').replace(/'/g,'\\\'');
}
async function lockSelectedApps() {
  const pool = (latest && latest.availableApps) ? latest.availableApps : [];
  const chosen = pool.filter(a => !!selectedPickerKeys[String(a.processName || a.displayName || '')]);
  if (!chosen.length) return;
  try {
    await api('/api/apps/lock-batch', { apps: chosen });
    closeAddAppsModal();
    refreshState();
  } catch (e) { alert(e.message); }
}
async function browseAppFromModal() {
  try {
    const res = await api('/api/apps/browse', {});
    if (!res.cancelled) { closeAddAppsModal(); refreshState(); }
  } catch (e) { alert(e.message); }
}
function openAddFilesModal() {
  document.getElementById('addFilesModal').style.display = 'flex';
}
function closeAddFilesModal() {
  document.getElementById('addFilesModal').style.display = 'none';
}
async function pickFileFromModal(isDir) {
  const keepShortcut = (document.getElementById('fileMode').value || '1') === '1';
  try {
    const res = await api('/api/files/pick', { isDirectory: isDir, keepShortcut: keepShortcut });
    if (!res.cancelled) { closeAddFilesModal(); refreshState(); }
  } catch (e) { alert(e.message); }
}

function escHtml(s) {
  return String(s || '').replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;');
}

function unlockAppAt(idx) {
  const a = renderedApps[idx];
  if (a) openUnlockModal('app', a.id, a.displayName);
}

function unlockFileAt(idx) {
  const f = renderedFiles[idx];
  if (f) openUnlockModal('file', f.id, f.displayName);
}

function lockFileAt(idx) {
  const f = renderedFiles[idx];
  if (f) lockFile(f.id);
}

function restoreFileAt(idx) {
  const f = renderedFiles[idx];
  if (f) restoreFile(f.id);
}

async function toggleAppAt(idx, shouldLock) {
  const appObj = renderedApps[idx];
  if (!appObj) return;
  await api('/api/apps/toggle', { app: appObj, lock: shouldLock });
  refreshState();
}

async function browseApp() {
  try { await api('/api/apps/browse', {}); refreshState(); }
  catch (e) { alert(e.message); }
}
async function addAppByPath() {
  const inp = document.getElementById('customAppPath');
  const p = (inp.value || '').trim();
  if (!p) return;
  try { await api('/api/apps/add-path', { path: p }); inp.value = ''; closeAddAppsModal(); refreshState(); }
  catch (e) { alert(e.message); }
}
async function addFilesByPath() {
  const inp = document.getElementById('customFilePath');
  const p = (inp.value || '').trim();
  if (!p) return;
  const keepShortcut = (document.getElementById('fileMode').value || '1') === '1';
  try { await api('/api/files/add-paths', { path: p, keepShortcut: keepShortcut }); inp.value = ''; closeAddFilesModal(); refreshState(); }
  catch (e) { alert(e.message); }
}
async function lockFile(id) { await api('/api/files/lock/' + id, {}); refreshState(); }
async function restoreFile(id) { if (confirm('Decrypt and remove protection?')) { await api('/api/files/restore/' + id, {}); refreshState(); } }
async function lockAll() { await api('/api/lock-all', {}); refreshState(); }
async function clearTheft() { if (confirm('Delete theft photos?')) { await api('/api/theft/clear', {}); refreshState(); } }
async function clearEvents() { if (confirm('Clear activity log?')) { await api('/api/events/clear', {}); refreshState(); } }

async function openUnlockModal(kind, id, name) {
  activeModalCtx = { mode: 'unlock', kind, id, name };
  document.getElementById('fmTitle').textContent = 'Unlock ' + name;
  document.getElementById('fmPwdWrap').style.display = 'block';
  document.getElementById('fmPwd').value = '';
  const hasCam = await detectCameraHardware();
  const hasFaces = latest && Number(latest.enrolledFaceCount || 0) > 0;
  const fmVid = document.getElementById('fmVideo');
  const fmActions = document.getElementById('fmActions');
  document.getElementById('faceModal').style.display = 'flex';
  if (hasCam && hasFaces) {
    fmVid.style.display = 'block';
    fmActions.innerHTML = `<button class=""btn btn-blue"" style=""flex:1;"" onclick=""submitModalFace()"">Verify Owner Face</button>`;
    startCam(fmVid, document.getElementById('fmHint'));
  } else {
    stopCam();
    fmVid.style.display = 'none';
    fmActions.innerHTML = '';
    document.getElementById('fmHint').textContent = hasCam
      ? 'Camera detected — unlock with Password/PIN below, then complete mandatory Face Enrollment in Dashboard.'
      : 'No camera detected on this computer — unlock with AppLock Password / PIN below.';
    document.getElementById('fmPwd').focus();
  }
}

function openReenroll() {
  setupPoses = [];
  activeModalCtx = { mode: 'reenroll' };
  document.getElementById('fmTitle').textContent = 'Re-Enroll Owner Face (0/3)';
  document.getElementById('fmPwdWrap').style.display = 'none';
  const fmVid = document.getElementById('fmVideo');
  fmVid.style.display = 'block';
  document.getElementById('fmActions').innerHTML = `<button class=""btn btn-blue"" onclick=""captureReenrollPose()"">Capture Pose</button><button class=""btn btn-slate"" onclick=""closeFaceModal()"">Cancel</button>`;
  document.getElementById('faceModal').style.display = 'flex';
  startCam(fmVid, document.getElementById('fmHint'));
}

async function captureReenrollPose() {
  const b64 = captureFrame(document.getElementById('fmVideo'));
  if (!b64) return;
  const chk = await api('/api/face/check', { faceImageBase64: b64 });
  if (!chk.detected) { document.getElementById('fmHint').textContent = chk.hint || 'No face detected'; return; }
  setupPoses.push({ poseLabel: POSE_LABELS[setupPoses.length] || 'Pose', faceImageBase64: b64 });
  document.getElementById('fmTitle').textContent = 'Re-Enroll Owner Face (' + setupPoses.length + '/3)';
  if (setupPoses.length >= 3) {
    await api('/api/face/reenroll', { samples: setupPoses });
    closeFaceModal();
    refreshState();
  }
}

async function submitModalFace() {
  const b64 = captureFrame(document.getElementById('fmVideo'));
  if (!b64 || !activeModalCtx) return;
  document.getElementById('fmHint').textContent = 'Verifying face...';
  try {
    const endpoint = activeModalCtx.kind === 'file' ? ('/api/files/unlock/' + activeModalCtx.id) : '/api/apps/unlock';
    const res = await api(endpoint, { id: activeModalCtx.id, faceImageBase64: b64 });
    if (res.matched) { closeFaceModal(); refreshState(); }
    else { document.getElementById('fmHint').textContent = res.message || 'Face did not match owner.'; }
  } catch (e) { document.getElementById('fmHint').textContent = e.message; }
}

async function submitModalPwd() {
  const pwd = document.getElementById('fmPwd').value;
  if (!pwd || !activeModalCtx) return;
  const endpoint = activeModalCtx.kind === 'file' ? ('/api/files/unlock/' + activeModalCtx.id) : '/api/apps/unlock';
  const res = await api(endpoint, { id: activeModalCtx.id, password: pwd });
  if (res.matched) { closeFaceModal(); refreshState(); }
  else { document.getElementById('fmHint').textContent = res.message || 'Incorrect password.'; }
}

function closeFaceModal() {
  stopCam();
  document.getElementById('faceModal').style.display = 'none';
  activeModalCtx = null;
}

async function verifyUnlockCam() {
  const b64 = captureFrame(document.getElementById('uVideo'));
  if (!b64) return;
  const endpoint = PAGE_TARGET_KIND === 'file' ? ('/api/files/unlock/' + PAGE_TARGET_ID) : '/api/apps/unlock';
  const res = await api(endpoint, { id: PAGE_TARGET_ID, faceImageBase64: b64 });
  document.getElementById('uStatus').textContent = res.message || '';
  if (res.matched) window.close();
}

async function submitUnlockPassword() {
  const pwd = document.getElementById('uPass').value;
  const endpoint = PAGE_TARGET_KIND === 'file' ? ('/api/files/unlock/' + PAGE_TARGET_ID) : '/api/apps/unlock';
  const res = await api(endpoint, { id: PAGE_TARGET_ID, password: pwd });
  document.getElementById('uStatus').textContent = res.message || '';
  if (res.matched) window.close();
}

async function saveSettings() {
  await api('/api/settings', {
    allowFaceUnlock: document.getElementById('setFace').checked,
    allowPasswordUnlock: document.getElementById('setPwd').checked,
    autoRelockOnAppQuit: document.getElementById('setQuit').checked,
    autoRelockOnScreenLock: document.getElementById('setWinLock').checked,
    captureTheftPhotos: document.getElementById('setTheft').checked
  });
  refreshState();
}

async function changePwd() {
  const np = document.getElementById('newPwd').value;
  if (np.length < 4) return alert('Minimum 4 characters');
  await api('/api/password/change', { password: np });
  document.getElementById('newPwd').value = '';
  alert('AppLock password updated.');
}

async function refreshState() {
  const hasCam = await detectCameraHardware();
  if (IS_UNLOCK_PAGE) {
    document.getElementById('unlockPage').style.display = 'block';
    document.getElementById('unlockTitle').textContent = 'Unlock ' + PAGE_TARGET_NAME;
    let st = null;
    try { st = await api('/api/status'); } catch (e) {}
    const hasFaces = st && Number(st.enrolledFaceCount || 0) > 0;
    if (hasCam && hasFaces) {
      document.getElementById('uFaceBox').style.display = 'block';
      startCam(document.getElementById('uVideo'), document.getElementById('uStatus'));
    } else {
      stopCam();
      document.getElementById('uFaceBox').style.display = 'none';
      document.getElementById('uStatus').textContent = hasCam
        ? 'Camera detected — unlock with Password below, then enroll your face in AppLock.'
        : 'No camera detected — Face Recognition optional (enter Password / PIN below).';
      document.getElementById('uPass').focus();
    }
    return;
  }
  const st = await api('/api/status');
  latest = st;
  if (!st.initialized) {
    document.getElementById('setupView').style.display = 'block';
    document.getElementById('dashView').style.display = 'none';
    if (!document.getElementById('sOwner').value) {
      document.getElementById('sOwner').value = st.ownerName || '';
    }
    updateSetupUi();
    if (hasCam && !activeStream) {
      await startCam(document.getElementById('sVideo'), document.getElementById('sFaceHint'));
      updateSetupUi();
    } else if (!hasCam) {
      stopCam();
    }
    return;
  }
  document.getElementById('setupView').style.display = 'none';
  document.getElementById('dashView').style.display = 'block';
  const enrolledCount = Number(st.enrolledFaceCount || 0);
  document.getElementById('camRequiredBanner').style.display = (hasCam && enrolledCount === 0) ? 'block' : 'none';
  document.getElementById('pcMeta').textContent = st.machineName + ' | Binding ' + st.bindingId + ' | ' + st.theftDirectory;
  document.getElementById('mApps').textContent = st.lockedAppsCount;
  document.getElementById('mFiles').textContent = st.lockedFilesCount;
  document.getElementById('mOpen').textContent = st.unlockedCount;
  document.getElementById('mTheft').textContent = st.theftPhotos.length;
  renderApps();
  renderFiles();

  document.getElementById('theftDirLabel').textContent = 'Folder: ' + st.theftDirectory;
  document.getElementById('theftGrid').innerHTML = st.theftPhotos.length ? st.theftPhotos.map(p =>
    `<div class=""photo-card""><img src=""/api/theft/photo/${encodeURIComponent(p)}?local=${LOCAL_SECRET}"" /><div class=""sub"" style=""padding:8px;"">${p}</div></div>`
  ).join('') : '<div class=""sub"">No intruder photos recorded.</div>';

  document.getElementById('eventsList').innerHTML = st.events.length ? st.events.map(e =>
    `<div class=""row""><div><div>${e.detail}</div><div class=""sub"">${e.timestamp}</div></div></div>`
  ).join('') : '<div class=""sub"">No events yet.</div>';

  const cfg = st.settings;
  const setFace = document.getElementById('setFace');
  const setPwd = document.getElementById('setPwd');
  const setCamNote = document.getElementById('setCamNote');
  if (hasCam) {
    setFace.checked = true;
    setFace.disabled = true;
    setPwd.checked = enrolledCount === 0 ? true : !!cfg.AllowPasswordUnlock;
    setPwd.disabled = enrolledCount === 0;
    setCamNote.style.color = enrolledCount === 0 ? '#fbbf24' : '#93c5fd';
    setCamNote.textContent = enrolledCount === 0
      ? 'Camera detected: complete mandatory Face Enrollment above (Password remains enabled until enrolled).'
      : 'Camera detected: Owner Face Unlock is mandatory whenever a camera is connected.';
  } else {
    setFace.checked = false;
    setFace.disabled = true;
    setPwd.checked = true;
    setPwd.disabled = true;
    setCamNote.style.color = '#94a3b8';
    setCamNote.textContent = 'No camera detected: Face Recognition is optional and Password / PIN unlock stays active.';
  }
  document.getElementById('setQuit').checked = !!cfg.AutoRelockOnAppQuit;
  document.getElementById('setWinLock').checked = !!cfg.AutoRelockOnScreenLock;
  document.getElementById('setTheft').checked = !!cfg.CaptureTheftPhotos;
}

refreshState();
if (!IS_UNLOCK_PAGE) setInterval(refreshState, 3000);
</script>
</body>
</html>";
    }
}
