using System;
using System.Collections.Generic;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Web.Script.Serialization;

namespace AppLockWindows
{
    public static class WinCryptoVault
    {
        private static readonly byte[] MagicHeader = Encoding.ASCII.GetBytes("ALW1");
        private static readonly byte[] FolderArchiveMagic = Encoding.ASCII.GetBytes("ALWDIR1\0");
        private static readonly byte[] DpapiEntropy = Encoding.UTF8.GetBytes("AppLockWindows-DPAPI-v1");
        private static readonly JavaScriptSerializer Json = CreateSerializer();

        private static JavaScriptSerializer CreateSerializer()
        {
            var s = new JavaScriptSerializer();
            s.MaxJsonLength = 64 * 1024 * 1024;
            return s;
        }

        public static string SerializeJson<T>(T value)
        {
            return Json.Serialize(value);
        }

        public static T DeserializeJson<T>(string raw)
        {
            return Json.Deserialize<T>(raw);
        }

        public static byte[] RandomBytes(int length)
        {
            var buf = new byte[length];
            using (var rng = new RNGCryptoServiceProvider())
            {
                rng.GetBytes(buf);
            }
            return buf;
        }

        public static string GenerateHexToken(int byteCount)
        {
            byte[] bytes = RandomBytes(byteCount);
            var sb = new StringBuilder(bytes.Length * 2);
            for (int i = 0; i < bytes.Length; i++)
            {
                sb.Append(bytes[i].ToString("x2"));
            }
            return sb.ToString();
        }

        public static byte[] Pbkdf2Sha256(string password, byte[] salt, int iterations, int outputLength)
        {
            byte[] pwdBytes = Encoding.UTF8.GetBytes(password ?? "");
            using (var hmac = new HMACSHA256(pwdBytes))
            {
                int hashLen = 32;
                int blocks = (outputLength + hashLen - 1) / hashLen;
                byte[] output = new byte[outputLength];
                byte[] blockInput = new byte[salt.Length + 4];
                Buffer.BlockCopy(salt, 0, blockInput, 0, salt.Length);

                int offset = 0;
                for (int blockIndex = 1; blockIndex <= blocks; blockIndex++)
                {
                    blockInput[salt.Length] = (byte)((blockIndex >> 24) & 0xff);
                    blockInput[salt.Length + 1] = (byte)((blockIndex >> 16) & 0xff);
                    blockInput[salt.Length + 2] = (byte)((blockIndex >> 8) & 0xff);
                    blockInput[salt.Length + 3] = (byte)(blockIndex & 0xff);

                    byte[] u = hmac.ComputeHash(blockInput);
                    byte[] t = new byte[u.Length];
                    Buffer.BlockCopy(u, 0, t, 0, u.Length);

                    for (int iter = 1; iter < iterations; iter++)
                    {
                        u = hmac.ComputeHash(u);
                        for (int j = 0; j < t.Length; j++)
                        {
                            t[j] ^= u[j];
                        }
                    }

                    int toCopy = Math.Min(hashLen, outputLength - offset);
                    Buffer.BlockCopy(t, 0, output, offset, toCopy);
                    offset += toCopy;
                }
                return output;
            }
        }

        public static bool ConstantTimeEquals(byte[] a, byte[] b)
        {
            if (a == null || b == null || a.Length != b.Length)
            {
                return false;
            }
            int diff = 0;
            for (int i = 0; i < a.Length; i++)
            {
                diff |= a[i] ^ b[i];
            }
            return diff == 0;
        }

        private static byte[] DeriveSubkey(byte[] masterKey, byte[] salt, string label)
        {
            byte[] labelBytes = Encoding.UTF8.GetBytes(label);
            byte[] input = new byte[salt.Length + labelBytes.Length];
            Buffer.BlockCopy(salt, 0, input, 0, salt.Length);
            Buffer.BlockCopy(labelBytes, 0, input, salt.Length, labelBytes.Length);
            using (var hmac = new HMACSHA256(masterKey))
            {
                return hmac.ComputeHash(input);
            }
        }

        public static byte[] EncryptBytes(byte[] plaintext, byte[] masterKey)
        {
            if (masterKey == null || masterKey.Length < 32)
            {
                throw new ArgumentException("Master key must be at least 256 bits.");
            }
            byte[] salt = RandomBytes(16);
            byte[] iv = RandomBytes(16);
            byte[] encKey = DeriveSubkey(masterKey, salt, "ALW1-ENC");
            byte[] macKey = DeriveSubkey(masterKey, salt, "ALW1-MAC");

            byte[] cipherBytes;
            using (var aes = new AesCryptoServiceProvider())
            {
                aes.KeySize = 256;
                aes.BlockSize = 128;
                aes.Mode = CipherMode.CBC;
                aes.Padding = PaddingMode.PKCS7;
                aes.Key = encKey;
                aes.IV = iv;

                using (var ms = new MemoryStream())
                {
                    using (var cs = new CryptoStream(ms, aes.CreateEncryptor(), CryptoStreamMode.Write))
                    {
                        cs.Write(plaintext, 0, plaintext.Length);
                        cs.FlushFinalBlock();
                    }
                    cipherBytes = ms.ToArray();
                }
            }

            int payloadLen = MagicHeader.Length + salt.Length + iv.Length + cipherBytes.Length;
            byte[] envelope = new byte[payloadLen + 32];
            int pos = 0;
            Buffer.BlockCopy(MagicHeader, 0, envelope, pos, MagicHeader.Length);
            pos += MagicHeader.Length;
            Buffer.BlockCopy(salt, 0, envelope, pos, salt.Length);
            pos += salt.Length;
            Buffer.BlockCopy(iv, 0, envelope, pos, iv.Length);
            pos += iv.Length;
            Buffer.BlockCopy(cipherBytes, 0, envelope, pos, cipherBytes.Length);
            pos += cipherBytes.Length;

            using (var hmac = new HMACSHA256(macKey))
            {
                byte[] tag = hmac.ComputeHash(envelope, 0, payloadLen);
                Buffer.BlockCopy(tag, 0, envelope, pos, 32);
            }
            return envelope;
        }

        public static byte[] DecryptBytes(byte[] envelope, byte[] masterKey)
        {
            int headerMin = MagicHeader.Length + 16 + 16 + 32;
            if (envelope == null || envelope.Length < headerMin)
            {
                throw new CryptographicException("Invalid AppLock encrypted container.");
            }
            for (int i = 0; i < MagicHeader.Length; i++)
            {
                if (envelope[i] != MagicHeader[i])
                {
                    throw new CryptographicException("Unrecognized AppLock container header.");
                }
            }

            int pos = MagicHeader.Length;
            byte[] salt = new byte[16];
            Buffer.BlockCopy(envelope, pos, salt, 0, 16);
            pos += 16;

            byte[] iv = new byte[16];
            Buffer.BlockCopy(envelope, pos, iv, 0, 16);
            pos += 16;

            int payloadLen = envelope.Length - 32;
            int cipherLen = payloadLen - pos;
            if (cipherLen <= 0)
            {
                throw new CryptographicException("Corrupted AppLock container length.");
            }

            byte[] expectedTag = new byte[32];
            Buffer.BlockCopy(envelope, payloadLen, expectedTag, 0, 32);

            byte[] encKey = DeriveSubkey(masterKey, salt, "ALW1-ENC");
            byte[] macKey = DeriveSubkey(masterKey, salt, "ALW1-MAC");

            using (var hmac = new HMACSHA256(macKey))
            {
                byte[] actualTag = hmac.ComputeHash(envelope, 0, payloadLen);
                if (!ConstantTimeEquals(expectedTag, actualTag))
                {
                    throw new CryptographicException("Authentication check failed (wrong key or tampered file).");
                }
            }

            using (var aes = new AesCryptoServiceProvider())
            {
                aes.KeySize = 256;
                aes.BlockSize = 128;
                aes.Mode = CipherMode.CBC;
                aes.Padding = PaddingMode.PKCS7;
                aes.Key = encKey;
                aes.IV = iv;

                using (var ms = new MemoryStream())
                {
                    using (var cs = new CryptoStream(ms, aes.CreateDecryptor(), CryptoStreamMode.Write))
                    {
                        cs.Write(envelope, pos, cipherLen);
                        cs.FlushFinalBlock();
                    }
                    return ms.ToArray();
                }
            }
        }

        public static byte[] WrapKeyWithWindowsDPAPI(byte[] masterKey)
        {
            return ProtectedData.Protect(masterKey, DpapiEntropy, DataProtectionScope.CurrentUser);
        }

        public static byte[] UnwrapKeyWithWindowsDPAPI(byte[] wrapped)
        {
            return ProtectedData.Unprotect(wrapped, DpapiEntropy, DataProtectionScope.CurrentUser);
        }

        public static byte[] WrapKeyWithPassphrase(byte[] masterKey, string passphrase, out byte[] salt)
        {
            salt = RandomBytes(16);
            byte[] kek = Pbkdf2Sha256(passphrase, salt, 150000, 32);
            return EncryptBytes(masterKey, kek);
        }

        public static byte[] UnwrapKeyWithPassphrase(byte[] wrapped, string passphrase, byte[] salt)
        {
            byte[] kek = Pbkdf2Sha256(passphrase, salt, 150000, 32);
            return DecryptBytes(wrapped, kek);
        }

        public static string ComputePasswordHashBase64(string password, byte[] salt)
        {
            byte[] derived = Pbkdf2Sha256(password, salt, 120000, 32);
            return Convert.ToBase64String(derived);
        }

        public static bool VerifyPassword(string candidate, string saltBase64, string expectedHashBase64)
        {
            if (string.IsNullOrEmpty(candidate) || string.IsNullOrEmpty(saltBase64) || string.IsNullOrEmpty(expectedHashBase64))
            {
                return false;
            }
            try
            {
                byte[] salt = Convert.FromBase64String(saltBase64);
                byte[] expected = Convert.FromBase64String(expectedHashBase64);
                byte[] actual = Pbkdf2Sha256(candidate, salt, 120000, expected.Length);
                return ConstantTimeEquals(actual, expected);
            }
            catch
            {
                return false;
            }
        }

        public static string GetWindowsBindingId()
        {
            string raw = string.Format("{0}|{1}|{2}", Environment.MachineName, Environment.UserDomainName, Environment.UserName);
            using (var sha = SHA256.Create())
            {
                byte[] hash = sha.ComputeHash(Encoding.UTF8.GetBytes(raw));
                var sb = new StringBuilder(12);
                for (int i = 0; i < 6; i++)
                {
                    sb.Append(hash[i].ToString("X2"));
                }
                return sb.ToString();
            }
        }

        public static byte[] PackDirectory(string directoryPath)
        {
            string fullRoot = Path.GetFullPath(directoryPath).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            var dirs = new List<string>(Directory.GetDirectories(fullRoot, "*", SearchOption.AllDirectories));
            var files = new List<string>(Directory.GetFiles(fullRoot, "*", SearchOption.AllDirectories));

            using (var ms = new MemoryStream())
            using (var bw = new BinaryWriter(ms, Encoding.UTF8))
            {
                bw.Write(FolderArchiveMagic);
                bw.Write(dirs.Count + files.Count);

                for (int i = 0; i < dirs.Count; i++)
                {
                    string rel = MakeRelativePath(fullRoot, dirs[i]);
                    byte[] nameBytes = Encoding.UTF8.GetBytes(rel);
                    bw.Write((byte)1);
                    bw.Write(nameBytes.Length);
                    bw.Write(nameBytes);
                    bw.Write((long)0);
                }

                for (int i = 0; i < files.Count; i++)
                {
                    string rel = MakeRelativePath(fullRoot, files[i]);
                    byte[] nameBytes = Encoding.UTF8.GetBytes(rel);
                    byte[] data = File.ReadAllBytes(files[i]);
                    bw.Write((byte)0);
                    bw.Write(nameBytes.Length);
                    bw.Write(nameBytes);
                    bw.Write((long)data.Length);
                    bw.Write(data);
                }

                bw.Flush();
                return ms.ToArray();
            }
        }

        public static void UnpackDirectory(byte[] archiveBytes, string targetDirectory)
        {
            string fullRoot = Path.GetFullPath(targetDirectory);
            Directory.CreateDirectory(fullRoot);

            using (var ms = new MemoryStream(archiveBytes))
            using (var br = new BinaryReader(ms, Encoding.UTF8))
            {
                byte[] magic = br.ReadBytes(FolderArchiveMagic.Length);
                if (!ConstantTimeEquals(magic, FolderArchiveMagic))
                {
                    throw new InvalidDataException("Invalid AppLock directory archive.");
                }
                int entryCount = br.ReadInt32();
                for (int i = 0; i < entryCount; i++)
                {
                    byte kind = br.ReadByte();
                    int pathLen = br.ReadInt32();
                    if (pathLen <= 0 || pathLen > 8192)
                    {
                        throw new InvalidDataException("Invalid archive path length.");
                    }
                    string rel = Encoding.UTF8.GetString(br.ReadBytes(pathLen)).Replace('/', Path.DirectorySeparatorChar);
                    long len = br.ReadInt64();

                    if (rel.Contains("..") || Path.IsPathRooted(rel))
                    {
                        throw new InvalidDataException("Unsafe archive path.");
                    }

                    string dest = Path.GetFullPath(Path.Combine(fullRoot, rel));
                    if (!dest.StartsWith(fullRoot, StringComparison.OrdinalIgnoreCase))
                    {
                        throw new InvalidDataException("Path escape blocked.");
                    }

                    if (kind == 1)
                    {
                        Directory.CreateDirectory(dest);
                    }
                    else
                    {
                        string parent = Path.GetDirectoryName(dest);
                        if (!string.IsNullOrEmpty(parent))
                        {
                            Directory.CreateDirectory(parent);
                        }
                        byte[] data = br.ReadBytes((int)len);
                        File.WriteAllBytes(dest, data);
                    }
                }
            }
        }

        private static string MakeRelativePath(string root, string full)
        {
            string sub = full.Substring(root.Length).TrimStart(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            return sub.Replace(Path.DirectorySeparatorChar, '/');
        }
    }
}
