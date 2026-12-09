using System.Globalization;

namespace Tuna.Monitor;

public readonly record struct AnsiStyle(
    bool Bold = false,
    bool Dim = false,
    bool Italic = false,
    bool Underline = false,
    bool Inverse = false,
    uint? Foreground = null,
    uint? Background = null);

public readonly record struct AnsiSpan(string Text, AnsiStyle Style);

/// <summary>Bounded, presentation-only SGR parsing. Control strings never become text.</summary>
public static class AnsiOutput
{
    private static readonly uint[] Basic = [
        0x000000, 0xcd0000, 0x00cd00, 0xcdcd00, 0x0000ee, 0xcd00cd, 0x00cdcd, 0xe5e5e5,
        0x7f7f7f, 0xff0000, 0x00ff00, 0xffff00, 0x5c5cff, 0xff00ff, 0x00ffff, 0xffffff,
    ];

    public static IReadOnlyList<AnsiSpan> Parse(string text, ref AnsiStyle style)
    {
        ArgumentNullException.ThrowIfNull(text);
        var spans = new List<AnsiSpan>();
        int cursor = 0;
        int start = 0;
        while (cursor < text.Length)
        {
            char value = text[cursor];
            if (value == '\u001b')
            {
                Append(spans, text[start..cursor], style);
                cursor++;
                if (cursor < text.Length)
                {
                    switch (text[cursor])
                    {
                        case '[':
                            cursor++;
                            style = Csi(text, ref cursor, style, sgr: true);
                            break;
                        case ']':
                            cursor++;
                            ControlString(text, ref cursor, osc: true);
                            break;
                        case 'P' or 'X' or '^' or '_':
                            cursor++;
                            ControlString(text, ref cursor, osc: false);
                            break;
                        default:
                            while (cursor < text.Length && text[cursor] is >= '\x20' and <= '\x2f') { cursor++; }
                            if (cursor < text.Length && text[cursor] is >= '\x30' and <= '\x7e') { cursor++; }
                            break;
                    }
                }
                start = cursor;
            }
            else if (value is '\u009b' or '\u009d' or '\u0090' or '\u0098' or '\u009e' or '\u009f')
            {
                Append(spans, text[start..cursor], style);
                cursor++;
                if (value == '\u009b') { style = Csi(text, ref cursor, style, sgr: false); }
                else { ControlString(text, ref cursor, osc: value == '\u009d'); }
                start = cursor;
            }
            else if ((value < '\x20' && value != '\t') || value is >= '\x7f' and <= '\x9f')
            {
                Append(spans, text[start..cursor], style);
                cursor++;
                start = cursor;
            }
            else { cursor++; }
        }
        Append(spans, text[start..cursor], style);
        return Coalesced(spans);
    }

    private static void Append(List<AnsiSpan> spans, string text, AnsiStyle style)
    {
        if (text.Length > 0) { spans.Add(new AnsiSpan(text, style)); }
    }

    internal static IReadOnlyList<AnsiSpan> Coalesced(IEnumerable<AnsiSpan> spans)
    {
        var result = new List<AnsiSpan>();
        var text = new System.Text.StringBuilder();
        AnsiStyle? style = null;
        foreach (var span in spans)
        {
            if (style is { } previous && previous != span.Style)
            {
                result.Add(new AnsiSpan(text.ToString(), previous));
                text.Clear();
            }
            style = span.Style;
            text.Append(span.Text);
        }
        if (style is { } last) { result.Add(new AnsiSpan(text.ToString(), last)); }
        return result;
    }

    private static AnsiStyle Csi(string text, ref int cursor, AnsiStyle style, bool sgr)
    {
        int start = cursor;
        while (cursor < text.Length && text[cursor] is not (>= '\x40' and <= '\x7e') && text[cursor] != '\u001b')
        {
            cursor++;
        }
        if (cursor < text.Length && text[cursor] != '\u001b')
        {
            if (sgr && text[cursor] == 'm') { style = Apply(text[start..cursor], style); }
            cursor++;
        }
        return style;
    }

    private static void ControlString(string text, ref int cursor, bool osc)
    {
        while (cursor < text.Length)
        {
            if (text[cursor] == '\u009c' || (osc && text[cursor] == '\a'))
            {
                cursor++;
                return;
            }
            if (text[cursor] == '\u001b' && cursor + 1 < text.Length && text[cursor + 1] == '\\')
            {
                cursor += 2;
                return;
            }
            cursor++;
        }
    }

    private static uint Indexed(int value)
    {
        if (value < 16) { return Basic[value]; }
        if (value >= 232)
        {
            uint gray = (uint)(8 + (10 * (value - 232)));
            return (gray << 16) | (gray << 8) | gray;
        }
        uint[] levels = [0, 95, 135, 175, 215, 255];
        int cube = value - 16;
        return (levels[cube / 36] << 16) | (levels[cube / 6 % 6] << 8) | levels[cube % 6];
    }

    private static uint? Color(string[] values)
    {
        var numbers = new int[values.Length];
        for (int index = 0; index < values.Length; index++)
        {
            if (!int.TryParse(values[index], NumberStyles.None, CultureInfo.InvariantCulture, out numbers[index])
                || numbers[index] is < 0 or > 255) { return null; }
        }
        return numbers.Length switch
        {
            1 => Indexed(numbers[0]),
            3 => (uint)((numbers[0] << 16) | (numbers[1] << 8) | numbers[2]),
            _ => null,
        };
    }

    private static AnsiStyle Apply(string parameters, AnsiStyle original)
    {
        if (parameters.Any(value => value is not (>= '0' and <= '9') && value is not (';' or ':'))) { return original; }
        string[] parts = parameters.Split(';');
        var style = original;
        for (int index = 0; index < parts.Length; index++)
        {
            string part = parts[index];
            if (part.Contains(':', StringComparison.Ordinal))
            {
                string[] fields = part.Split(':');
                if (!int.TryParse(fields[0], NumberStyles.None, CultureInfo.InvariantCulture, out int command)
                    || command is not (38 or 48) || fields.Length < 3
                    || !int.TryParse(fields[1], NumberStyles.None, CultureInfo.InvariantCulture, out int mode)) { return original; }
                string[] components;
                if (mode == 5 && fields.Length == 3) { components = [fields[2]]; }
                else if (mode == 2 && fields.Length == 5) { components = fields[2..]; }
                else if (mode == 2 && fields.Length == 6 && fields[2].Length == 0) { components = fields[3..]; }
                else { return original; }
                if (Color(components) is not { } color) { return original; }
                style = command == 38 ? style with { Foreground = color } : style with { Background = color };
                continue;
            }
            int code = 0;
            if (part.Length > 0 && !int.TryParse(part, NumberStyles.None, CultureInfo.InvariantCulture, out code)) { return original; }
            switch (code)
            {
                case 0: style = default; break;
                case 1: style = style with { Bold = true }; break;
                case 2: style = style with { Dim = true }; break;
                case 3: style = style with { Italic = true }; break;
                case 4: style = style with { Underline = true }; break;
                case 7: style = style with { Inverse = true }; break;
                case 22: style = style with { Bold = false, Dim = false }; break;
                case 23: style = style with { Italic = false }; break;
                case 24: style = style with { Underline = false }; break;
                case 27: style = style with { Inverse = false }; break;
                case >= 30 and <= 37: style = style with { Foreground = Indexed(code - 30) }; break;
                case >= 90 and <= 97: style = style with { Foreground = Indexed(code - 90 + 8) }; break;
                case >= 40 and <= 47: style = style with { Background = Indexed(code - 40) }; break;
                case >= 100 and <= 107: style = style with { Background = Indexed(code - 100 + 8) }; break;
                case 39: style = style with { Foreground = null }; break;
                case 49: style = style with { Background = null }; break;
                case 38 or 48:
                    if (index + 1 >= parts.Length
                        || !int.TryParse(parts[index + 1], NumberStyles.None, CultureInfo.InvariantCulture, out int mode)
                        || mode is not (5 or 2)) { return original; }
                    int count = mode == 5 ? 1 : 3;
                    if (index + 1 + count >= parts.Length || Color(parts[(index + 2)..(index + 2 + count)]) is not { } color) { return original; }
                    style = code == 38 ? style with { Foreground = color } : style with { Background = color };
                    index += count + 1;
                    break;
            }
        }
        return style;
    }

    public static uint Blend(uint foreground, uint background, double opacity)
    {
        uint result = 0;
        foreach (int shift in new[] { 16, 8, 0 })
        {
            double component = ((foreground >> shift) & 255) * opacity + ((background >> shift) & 255) * (1 - opacity);
            result |= (uint)Math.Round(component, MidpointRounding.AwayFromZero) << shift;
        }
        return result;
    }

    public static double Contrast(uint foreground, uint background)
    {
        static double Luminance(uint rgb)
        {
            double Channel(int shift)
            {
                double value = ((rgb >> shift) & 255) / 255.0;
                return value <= 0.04045 ? value / 12.92 : Math.Pow((value + 0.055) / 1.055, 2.4);
            }
            return (Channel(16) * 0.2126) + (Channel(8) * 0.7152) + (Channel(0) * 0.0722);
        }
        double a = Luminance(foreground);
        double b = Luminance(background);
        return (Math.Max(a, b) + 0.05) / (Math.Min(a, b) + 0.05);
    }

    public static (uint Foreground, uint Background) Colors(AnsiStyle style, uint foreground, uint background)
    {
        uint fg = style.Foreground ?? foreground;
        uint bg = style.Background ?? background;
        if (style.Inverse) { (fg, bg) = (bg, fg); }
        if (style.Dim) { fg = Blend(fg, bg, 0.5); }
        if (Contrast(fg, bg) < 4.5)
        {
            double bestDistance = double.PositiveInfinity;
            uint best = fg;
            foreach (uint target in new[] { 0u, 0xffffffu })
            {
                if (Contrast(target, bg) < 4.5) { continue; }
                double low = 0;
                double high = 1;
                for (int iteration = 0; iteration < 24; iteration++)
                {
                    double mid = (low + high) / 2;
                    if (Contrast(Blend(target, fg, mid), bg) >= 4.5) { high = mid; }
                    else { low = mid; }
                }
                uint color = Blend(target, fg, high);
                double distance = new[] { 16, 8, 0 }.Sum(shift =>
                {
                    double delta = (double)((color >> shift) & 255) - ((fg >> shift) & 255);
                    return delta * delta;
                });
                if (distance < bestDistance) { best = color; bestDistance = distance; }
            }
            fg = best;
        }
        return (fg, bg);
    }
}
