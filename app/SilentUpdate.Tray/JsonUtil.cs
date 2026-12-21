using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;
using System.Web.Script.Serialization;

namespace SilentUpdateTray
{
    internal static class JsonUtil
    {
        private static JavaScriptSerializer Serializer
        {
            get { return new JavaScriptSerializer { MaxJsonLength = 32 * 1024 * 1024 }; }
        }
        private static readonly UTF8Encoding Utf8NoBom = new UTF8Encoding(false);

        public static Dictionary<string, object> ReadObject(string path)
        {
            string text = null;
            int missingAttempts = 0;
            int ioAttempts = 0;
            while (true)
            {
                try
                {
                    using (FileStream stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete))
                    using (StreamReader reader = new StreamReader(stream, Encoding.UTF8, true))
                    {
                        text = reader.ReadToEnd();
                    }
                    break;
                }
                catch (DirectoryNotFoundException)
                {
                    return new Dictionary<string, object>();
                }
                catch (FileNotFoundException)
                {
                    missingAttempts++;
                    if (missingAttempts >= 6)
                    {
                        return new Dictionary<string, object>();
                    }
                    System.Threading.Thread.Sleep(10);
                }
                catch (IOException)
                {
                    ioAttempts++;
                    if (ioAttempts >= 10)
                    {
                        throw;
                    }
                    System.Threading.Thread.Sleep(10);
                }
            }
            if (string.IsNullOrWhiteSpace(text))
            {
                return new Dictionary<string, object>();
            }
            return ParseObject(text);
        }

        public static Dictionary<string, object> ParseObject(string text)
        {
            object value = Serializer.DeserializeObject(text);
            Dictionary<string, object> dict = value as Dictionary<string, object>;
            return dict ?? new Dictionary<string, object>();
        }

        public static void WriteObjectAtomic(string path, object value)
        {
            string directory = Path.GetDirectoryName(path);
            if (!string.IsNullOrEmpty(directory))
            {
                Directory.CreateDirectory(directory);
            }
            string temp = path + ".tmp." + System.Diagnostics.Process.GetCurrentProcess().Id + "." + Guid.NewGuid().ToString("N");
            File.WriteAllText(temp, SerializePretty(value), Utf8NoBom);
            try
            {
                if (File.Exists(path))
                {
                    File.Replace(temp, path, null);
                }
                else
                {
                    File.Move(temp, path);
                }
            }
            finally
            {
                if (File.Exists(temp))
                {
                    try { File.Delete(temp); } catch { }
                }
            }
        }

        public static string SerializePretty(object value)
        {
            StringBuilder builder = new StringBuilder();
            WriteValue(builder, value, 0);
            builder.AppendLine();
            return builder.ToString();
        }

        private static void WriteValue(StringBuilder builder, object value, int indent)
        {
            if (value == null)
            {
                builder.Append("null");
                return;
            }

            IDictionary<string, object> stringDict = value as IDictionary<string, object>;
            if (stringDict != null)
            {
                WriteObject(builder, stringDict, indent);
                return;
            }

            IDictionary dict = value as IDictionary;
            if (dict != null)
            {
                List<KeyValuePair<string, object>> pairs = new List<KeyValuePair<string, object>>();
                foreach (DictionaryEntry entry in dict)
                {
                    pairs.Add(new KeyValuePair<string, object>(Convert.ToString(entry.Key, CultureInfo.InvariantCulture), entry.Value));
                }
                WritePairs(builder, pairs, indent);
                return;
            }

            IEnumerable enumerable = value as IEnumerable;
            if (enumerable != null && !(value is string))
            {
                List<object> items = new List<object>();
                foreach (object item in enumerable)
                {
                    items.Add(item);
                }
                if (items.Count == 0)
                {
                    builder.Append("[]");
                    return;
                }
                builder.AppendLine("[");
                for (int i = 0; i < items.Count; i++)
                {
                    AppendIndent(builder, indent + 1);
                    WriteValue(builder, items[i], indent + 1);
                    if (i < items.Count - 1) builder.Append(",");
                    builder.AppendLine();
                }
                AppendIndent(builder, indent);
                builder.Append("]");
                return;
            }

            if (value is string)
            {
                builder.Append(Serializer.Serialize((string)value));
            }
            else if (value is bool)
            {
                builder.Append(((bool)value) ? "true" : "false");
            }
            else if (value is int || value is long || value is decimal || value is double || value is float)
            {
                builder.Append(Convert.ToString(value, CultureInfo.InvariantCulture));
            }
            else
            {
                builder.Append(Serializer.Serialize(value));
            }
        }

        private static void WriteObject(StringBuilder builder, IDictionary<string, object> dict, int indent)
        {
            List<KeyValuePair<string, object>> pairs = new List<KeyValuePair<string, object>>();
            foreach (KeyValuePair<string, object> pair in dict)
            {
                pairs.Add(pair);
            }
            WritePairs(builder, pairs, indent);
        }

        private static void WritePairs(StringBuilder builder, List<KeyValuePair<string, object>> pairs, int indent)
        {
            if (pairs.Count == 0)
            {
                builder.Append("{}");
                return;
            }
            builder.AppendLine("{");
            for (int i = 0; i < pairs.Count; i++)
            {
                AppendIndent(builder, indent + 1);
                builder.Append(Serializer.Serialize(pairs[i].Key));
                builder.Append(": ");
                WriteValue(builder, pairs[i].Value, indent + 1);
                if (i < pairs.Count - 1) builder.Append(",");
                builder.AppendLine();
            }
            AppendIndent(builder, indent);
            builder.Append("}");
        }

        private static void AppendIndent(StringBuilder builder, int indent)
        {
            builder.Append(' ', indent * 2);
        }

        public static Dictionary<string, object> GetDict(Dictionary<string, object> parent, string key)
        {
            if (parent == null) return null;
            return GetAny(parent, key, null) as Dictionary<string, object>;
        }

        public static object GetAny(Dictionary<string, object> parent, string key, object fallback)
        {
            if (parent == null) return fallback;
            object value;
            if (parent.TryGetValue(key, out value)) return value ?? fallback;
            // PowerShell emits PascalCase history fields and camelCase state fields.
            foreach (var pair in parent)
                if (string.Equals(pair.Key, key, StringComparison.OrdinalIgnoreCase)) return pair.Value ?? fallback;
            return fallback;
        }

        public static string GetString(Dictionary<string, object> parent, string key, string fallback)
        {
            object value = GetAny(parent, key, fallback);
            return value == null ? fallback : Convert.ToString(value, CultureInfo.InvariantCulture);
        }

        public static double GetDouble(Dictionary<string, object> parent, string key, double fallback)
        {
            object value = GetAny(parent, key, fallback);
            try { return Convert.ToDouble(value, CultureInfo.InvariantCulture); }
            catch { return fallback; }
        }

        public static int GetInt(Dictionary<string, object> parent, string key, int fallback)
        {
            object value = GetAny(parent, key, fallback);
            try { return Convert.ToInt32(value, CultureInfo.InvariantCulture); }
            catch { return fallback; }
        }

        public static bool GetBool(Dictionary<string, object> parent, string key, bool fallback)
        {
            object value = GetAny(parent, key, fallback);
            try { return Convert.ToBoolean(value, CultureInfo.InvariantCulture); }
            catch { return fallback; }
        }

        public static List<string> GetStringList(Dictionary<string, object> parent, string key)
        {
            List<string> result = new List<string>();
            IEnumerable items = GetAny(parent, key, null) as IEnumerable;
            if (items == null || items is string) return result;
            foreach (object item in items)
            {
                if (item != null) result.Add(Convert.ToString(item, CultureInfo.InvariantCulture));
            }
            return result;
        }

        public static void SetPath(Dictionary<string, object> root, string[] path, object value)
        {
            Dictionary<string, object> current = root;
            for (int i = 0; i < path.Length - 1; i++)
            {
                Dictionary<string, object> next = GetDict(current, path[i]);
                if (next == null)
                {
                    next = new Dictionary<string, object>();
                    current[path[i]] = next;
                }
                current = next;
            }
            current[path[path.Length - 1]] = value;
        }
    }
}
