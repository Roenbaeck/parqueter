using System.Text.RegularExpressions;
using Parquet;
using Parquet.Schema;

namespace Parqueter;

/// <summary>One file that was written.</summary>
public sealed record WrittenFile(string Path, long Rows, long Bytes);

/// <summary>What <see cref="ParquetOut.WriteAsync"/> wrote: the files in order, the number of rows and the size of the biggest row group.</summary>
public sealed record WriteResult(long Rows, IReadOnlyList<WrittenFile> Files, long LargestRowGroupBytes);

/// <summary>Writes rows to a Parquet file with an explicit schema, so types and nullability are exactly what the schema says.</summary>
public static class ParquetOut
{
    // Timestamps are stored as INT64 microseconds with the TIMESTAMP logical type, not adjusted to UTC, and times of day
    // as INT64 microseconds since midnight with the TIME logical type. Snowflake reads both correctly (TIMESTAMP_NTZ and TIME)
    // when the file format has USE_LOGICAL_TYPE = TRUE; see the README.

    /// <summary>
    /// The name of part <paramref name="number"/> of <paramref name="total"/> of <paramref name="path"/>: out/orders.parquet becomes
    /// out/orders_0001_of_0003.parquet. The "_of_" makes the parts recognisable, so an earlier run's leftovers can be found
    /// without touching other files such as out/orders_2024.parquet, and a missing part is visible in a listing.
    /// </summary>
    public static string PartPath(string path, int number, int total)
    {
        var directory = Path.GetDirectoryName(path);
        var name = $"{Path.GetFileNameWithoutExtension(path)}_{number:D4}_of_{total:D4}{Path.GetExtension(path)}";
        return string.IsNullOrEmpty(directory) ? name : Path.Combine(directory, name);
    }

    /// <summary>The parts of <paramref name="path"/> that already exist (out/orders_0001_of_0003.parquet, ...), in order.</summary>
    public static IReadOnlyList<string> ExistingParts(string path)
    {
        var directory = Path.GetDirectoryName(Path.GetFullPath(path))!;
        if (!Directory.Exists(directory)) return Array.Empty<string>();
        var pattern = new Regex(
            "^" + Regex.Escape(Path.GetFileNameWithoutExtension(path)) + @"_(\d{4,})_of_\d{4,}" + Regex.Escape(Path.GetExtension(path)) + "$",
            OperatingSystem.IsWindows() ? RegexOptions.IgnoreCase : RegexOptions.None);
        return Directory.EnumerateFiles(directory)
            .Select(f => (File: f, Match: pattern.Match(Path.GetFileName(f))))
            .Where(x => x.Match.Success)
            .OrderBy(x => long.Parse(x.Match.Groups[1].Value))
            .ThenBy(x => x.File, StringComparer.Ordinal)
            .Select(x => x.File)
            .ToList();
    }

    sealed class Part(string temp)
    {
        public string Temp { get; } = temp;
        public string Final { get; set; } = "";
        public long Rows { get; set; }
        public long Bytes { get; set; }
        public int Groups { get; set; }
    }

    /// <summary>
    /// Writes the rows to <paramref name="path"/>. With <paramref name="maxFileBytes"/> the rows are spread over several files in the
    /// order they arrive (orders_0001_of_0003.parquet, orders_0002_of_0003.parquet, ...): a file is closed when the next row group would take it
    /// beyond that size. The size is checked after every row group, so a file ends up somewhat below the size, and a single row
    /// group that is bigger than the size makes a file of its own, bigger than the size; use a smaller <paramref name="rowGroupSize"/>
    /// for finer control. Every file is complete and has the whole schema, even when there are no rows.
    /// All files are written under temporary names and renamed at the end, so a failure leaves nothing behind, and a run that makes
    /// fewer parts than an earlier one removes the old parts that are left over.
    /// </summary>
    public static async Task<WriteResult> WriteAsync(string path, TableSchema schema, IEnumerable<object?[]> rows, int rowGroupSize, long? maxFileBytes = null)
    {
        var fields = schema.Columns.Select(ToField).ToArray();
        var parquetSchema = new ParquetSchema(fields);
        var split = maxFileBytes is not null;
        if (split && maxFileBytes! < 1) throw new ArgumentOutOfRangeException(nameof(maxFileBytes), "The file size must be at least 1 byte.");

        var parts = new List<Part>();
        Part? current = null;
        FileStream? stream = null;
        ParquetWriter? writer = null;
        long total = 0, largestGroup = 0;
        var batch = new List<object?[]>(Math.Min(rowGroupSize, 100_000));

        async Task OpenAsync()
        {
            // Write to a temporary file so a failure half way never leaves a broken file under the real name. The real name of a
            // part is known when all are done (it says how many there are): orders.parquet.0002.tmp becomes orders_0002_of_0004.parquet.
            var part = new Part(split ? $"{path}.{parts.Count + 1:D4}.tmp" : path + ".tmp") { Final = path };
            stream = File.Create(part.Temp);
            parts.Add(part);
            current = part;
            writer = await ParquetWriter.CreateAsync(parquetSchema, stream);
        }

        async Task CloseAsync()
        {
            await writer!.DisposeAsync();      // writes the footer
            await stream!.DisposeAsync();
            current!.Bytes = new FileInfo(current.Temp).Length;
            writer = null;
            stream = null;
            current = null;
        }

        async Task FlushAsync()
        {
            if (batch.Count == 0) return;
            if (current is null) await OpenAsync();

            var before = stream!.Position;
            using (var group = writer!.CreateRowGroup())
            {
                for (var i = 0; i < fields.Length; i++)
                    await WriteColumnAsync(group, schema.Columns[i], fields[i], batch, i);
            }
            var groupBytes = stream.Position - before;
            largestGroup = Math.Max(largestGroup, groupBytes);
            total += batch.Count;
            current!.Rows += batch.Count;
            current.Groups++;
            batch.Clear();

            // Close the file now if another row group of this size would not fit. The footer of the file (about a quarter of a
            // kilobyte per column and row group) is part of what has to fit. The next row, if there is one, opens the next file.
            if (split)
            {
                var footer = 2048L + (long)fields.Length * current.Groups * 256;
                if (stream.Position + groupBytes + footer > maxFileBytes) await CloseAsync();
            }
        }

        try
        {
            foreach (var row in rows)
            {
                batch.Add(row);
                if (batch.Count >= rowGroupSize) await FlushAsync();
            }
            await FlushAsync();
            if (parts.Count == 0) await OpenAsync();   // no rows at all: one file that has the schema and nothing else
            if (current is not null) await CloseAsync();

            if (split)
            {
                for (var i = 0; i < parts.Count; i++) parts[i].Final = PartPath(path, i + 1, parts.Count);

                // A run that makes fewer parts than an earlier one must not leave the old parts to be loaded together with the new.
                var keep = new HashSet<string>(parts.Select(p => Path.GetFullPath(p.Final)), StringComparer.OrdinalIgnoreCase);
                foreach (var old in ExistingParts(path))
                    if (!keep.Contains(Path.GetFullPath(old))) File.Delete(old);
            }
            foreach (var part in parts) File.Move(part.Temp, part.Final, overwrite: true);
        }
        catch
        {
            try { if (writer is not null) await writer.DisposeAsync(); } catch { }
            try { if (stream is not null) await stream.DisposeAsync(); } catch { }
            foreach (var part in parts)
            {
                try { File.Delete(part.Temp); } catch (IOException) { }
                catch (UnauthorizedAccessException) { }
            }
            throw;
        }

        return new WriteResult(total, parts.Select(p => new WrittenFile(p.Final, p.Rows, p.Bytes)).ToList(), largestGroup);
    }

    static DataField ToField(Column c) => c.Type switch
    {
        ColumnType.String   => new DataField(c.Name, typeof(string), c.Nullable),
        ColumnType.Bool     => new DataField(c.Name, typeof(bool), c.Nullable),
        ColumnType.Int32    => new DataField(c.Name, typeof(int), c.Nullable),
        ColumnType.Int64    => new DataField(c.Name, typeof(long), c.Nullable),
        ColumnType.Double   => new DataField(c.Name, typeof(double), c.Nullable),
        ColumnType.Guid     => new DataField(c.Name, typeof(Guid), c.Nullable),
        ColumnType.Date     => new DataField(c.Name, typeof(DateOnly), c.Nullable),
        ColumnType.DateTime => new DateTimeDataField(c.Name, DateTimeFormat.Timestamp, isAdjustedToUTC: false, unit: DateTimeTimeUnit.Micros, isNullable: c.Nullable),
        ColumnType.Time     => new TimeDataField(c.Name, TimeUnitPrecision.Micros, c.Nullable) { IsAdjustedToUtc = false },
        ColumnType.Decimal  => new DecimalDataField(c.Name, c.Precision ?? 38, c.Scale ?? 0, isNullable: c.Nullable),
        _ => throw new InvalidOperationException($"Unhandled column type {c.Type}"),
    };

    static Task WriteColumnAsync(ParquetRowGroupWriter group, Column c, DataField field, List<object?[]> batch, int index) => c.Type switch
    {
        // Parquet.Net's string overload is annotated non-nullable but writes null for an optional field.
        ColumnType.String   => group.WriteAsync(field, (IReadOnlyCollection<string>)batch.Select(r => (string)r[index]!).ToArray()),
        ColumnType.Bool     => WriteStructAsync<bool>(group, field, batch, index, c.Nullable),
        ColumnType.Int32    => WriteStructAsync<int>(group, field, batch, index, c.Nullable),
        ColumnType.Int64    => WriteStructAsync<long>(group, field, batch, index, c.Nullable),
        ColumnType.Double   => WriteStructAsync<double>(group, field, batch, index, c.Nullable),
        ColumnType.Guid     => WriteStructAsync<Guid>(group, field, batch, index, c.Nullable),
        ColumnType.Date     => WriteStructAsync<DateOnly>(group, field, batch, index, c.Nullable),
        ColumnType.DateTime => WriteStructAsync<DateTime>(group, field, batch, index, c.Nullable),
        ColumnType.Decimal  => WriteStructAsync<decimal>(group, field, batch, index, c.Nullable),
        // A time of day is stored as the number of microseconds since midnight (a tick is 100 nanoseconds).
        ColumnType.Time     => WriteStructAsync<long>(group, field, batch, index, c.Nullable, v => ((TimeSpan)v).Ticks / 10),
        _ => throw new InvalidOperationException($"Unhandled column type {c.Type}"),
    };

    static Task WriteStructAsync<T>(ParquetRowGroupWriter group, DataField field, List<object?[]> batch, int index, bool nullable, Func<object, T>? convert = null)
        where T : struct
    {
        T Value(object v) => convert is null ? (T)v : convert(v);
        if (nullable)
        {
            var values = batch.Select(r => r[index] is null ? (T?)null : Value(r[index]!)).ToArray();
            return group.WriteAsync<T>(field, new ReadOnlyMemory<T?>(values));
        }
        else
        {
            var values = batch.Select(r => Value(r[index]!)).ToArray();
            return group.WriteAsync<T>(field, new ReadOnlyMemory<T>(values));
        }
    }
}
