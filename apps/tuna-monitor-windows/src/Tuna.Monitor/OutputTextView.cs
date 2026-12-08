using System.Globalization;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Media;

namespace Tuna.Monitor;

/// <summary>One native document preserves logical-line selection and accessibility when wrapping.</summary>
internal sealed class OutputTextView : RichTextBox
{
    private readonly OutputPreferences preferences;
    private readonly bool tail;
    private readonly Action? activate;
    private double widest;
    private double gutter;
    private bool offsetApplied;
    private WrapAdorner? wraps;
    private IReadOnlyList<OutputRow> rows = [];
    internal int PaintedContinuations { get; private set; }
    internal bool Activatable => this.activate is not null;

    public OutputTextView(OutputPreferences preferences, bool tail = false, string? actionTitle = null, Action? activate = null)
    {
        this.preferences = preferences;
        this.tail = tail;
        this.activate = activate;
        this.IsReadOnly = true;
        this.IsDocumentEnabled = true;
        this.IsUndoEnabled = false;
        this.BorderThickness = new Thickness(1);
        this.BorderBrush = Brushes.Transparent;
        this.Background = Brushes.Transparent;
        this.Padding = new Thickness(0);
        this.FontFamily = MainWindow.Mono;
        this.FontSize = 11;
        this.Document = new FlowDocument { PagePadding = new Thickness(4), ColumnWidth = double.PositiveInfinity };
        this.CommandBindings.Add(new CommandBinding(ApplicationCommands.Copy, (_, args) =>
        {
            try { Clipboard.SetDataObject(this.CopySelection(), true); }
            catch (ExternalException error)
            {
                MessageBox.Show($"Output could not be copied: {error.Message}", "Tuna Monitor", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
            args.Handled = true;
        }, (_, args) =>
        {
            args.CanExecute = !this.tail && !this.Selection.IsEmpty;
            args.Handled = true;
        }));
        this.VerticalScrollBarVisibility = ScrollBarVisibility.Auto;
        this.Cursor = activate is null ? Cursors.IBeam : Cursors.Hand;
        AutomationProperties.SetName(this, actionTitle ?? "Retained output");
        this.SizeChanged += (_, _) => this.LayoutDocument();
        // Offscreen fixtures do not raise Loaded. Attach here, but do not
        // invalidate: InvalidateVisual schedules another layout pass.
        this.LayoutUpdated += (_, _) =>
        {
            if (AdornerLayer.GetAdornerLayer(this) is { } layer && this.wraps is null)
            {
                this.wraps = new WrapAdorner(this) { IsHitTestVisible = false };
                layer.Add(this.wraps);
            }
            if (!this.offsetApplied && this.ActualWidth > 0)
            {
                this.offsetApplied = true;
                this.ScrollToHorizontalOffset(this.preferences.ScrollX);
            }
        };
        this.AddHandler(ScrollViewer.ScrollChangedEvent, new ScrollChangedEventHandler((_, _) => this.wraps?.InvalidateVisual()));
        this.Loaded += (_, _) =>
        {
            if (AdornerLayer.GetAdornerLayer(this) is { } layer && this.wraps is null)
            {
                this.wraps = new WrapAdorner(this);
                layer.Add(this.wraps);
            }
            this.LayoutDocument();
        };
        this.Unloaded += (_, _) =>
        {
            if (this.wraps is not null)
            {
                AdornerLayer.GetAdornerLayer(this)?.Remove(this.wraps);
                this.wraps = null;
            }
        };
    }

    public void ShowRows(IReadOnlyList<OutputRow> rows)
    {
        this.rows = rows;
        double horizontal = this.HorizontalOffset;
        double vertical = this.VerticalOffset;
        uint background = Composite(MainWindow.Tint(MainWindow.Secondary, 0.06), Rgb(SystemColors.WindowColor));
        if (this.activate is not null && this.IsMouseOver)
        {
            background = Composite(MainWindow.Tint(MainWindow.Blue, 0.06), background);
        }
        var foreground = (SolidColorBrush)this.Foreground;
        var styles = new Dictionary<(AnsiStyle, uint), (SolidColorBrush Foreground, SolidColorBrush Background)>();
        var labels = new List<OutputTimestampLabel?>();
        OutputText? previous = null;
        foreach (var row in rows)
        {
            labels.Add(row.Line is { } line ? JobOutput.Timestamp(line, this.preferences.TimestampMode, this.preferences.TimeZone, previous) : null);
            if (row.Line is { } current) { previous = current; }
        }
        int timeCharacters = labels.Select(label => label?.Text?.Length is { } count ? count + 2 : 0).DefaultIfEmpty().Max();
        this.gutter = this.MeasureText(new string(' ', timeCharacters + 4));
        this.Document.Blocks.Clear();
        this.widest = 0;
        for (int index = 0; index < rows.Count; index++)
        {
            var row = rows[index];
            var paragraph = new Paragraph { Margin = new Thickness(0), LineHeight = 15, LineStackingStrategy = LineStackingStrategy.BlockLineHeight };
            string value;
            if (row.Line is { } line)
            {
                string prefix = timeCharacters > 0 ? (labels[index]?.Text ?? "").PadRight(timeCharacters) : "";
                paragraph.Padding = new Thickness(this.gutter, 0, 0, 0);
                paragraph.TextIndent = -this.gutter;
                paragraph.Inlines.Add(new Run(prefix) { Foreground = MainWindow.Secondary });
                paragraph.Inlines.Add(new Run(line.Stderr ? "err " : "    ") { Foreground = MainWindow.Red });
                if (line.Stderr) { paragraph.Background = MainWindow.Tint(MainWindow.Red, 0.08); }
                if (this.preferences.Colors && line.Spans.Count > 0)
                {
                    uint rowBackground = paragraph.Background is SolidColorBrush tint ? Composite(tint, background) : background;
                    foreach (var span in line.Spans)
                    {
                        var style = span.Style;
                        if (!styles.TryGetValue((style, rowBackground), out var colors))
                        {
                            var resolved = AnsiOutput.Colors(style, Composite(foreground, rowBackground), rowBackground);
                            colors = (Brush(resolved.Foreground), Brush(resolved.Background));
                            styles[(style, rowBackground)] = colors;
                        }
                        paragraph.Inlines.Add(new Run(span.Text)
                        {
                            Foreground = colors.Foreground,
                            Background = style.Background is not null || style.Inverse ? colors.Background : null,
                            FontWeight = style.Bold ? FontWeights.Bold : FontWeights.Normal,
                            FontStyle = style.Italic ? FontStyles.Italic : FontStyles.Normal,
                            TextDecorations = style.Underline ? System.Windows.TextDecorations.Underline : null,
                        });
                    }
                }
                else { paragraph.Inlines.Add(new Run(line.Text)); }
                paragraph.ToolTip = labels[index]?.Tooltip;
                value = prefix + (line.Stderr ? "err " : "    ") + line.Text;
            }
            else
            {
                value = row.Skipped ?? "";
                paragraph.Inlines.Add(new Run(value) { Foreground = MainWindow.Secondary });
                paragraph.Background = MainWindow.Tint(MainWindow.Secondary, 0.12);
            }
            this.widest = Math.Max(this.widest, this.MeasureText(value));
            this.Document.Blocks.Add(paragraph);
        }
        this.LayoutDocument();
        this.ScrollToHorizontalOffset(horizontal);
        this.ScrollToVerticalOffset(vertical);
    }

    internal DataObject CopySelection() => new(DataFormats.UnicodeText, this.Selection.Text, false);

    private static uint Rgb(Color color) => (uint)((color.R << 16) | (color.G << 8) | color.B);

    private static uint Composite(SolidColorBrush foreground, uint background) =>
        AnsiOutput.Blend(Rgb(foreground.Color), background, foreground.Color.A / 255.0);

    private static SolidColorBrush Brush(uint rgb)
    {
        var brush = new SolidColorBrush(Color.FromRgb((byte)(rgb >> 16), (byte)(rgb >> 8), (byte)rgb));
        brush.Freeze();
        return brush;
    }

    private double MeasureText(string text) => new FormattedText(
        text, CultureInfo.InvariantCulture, FlowDirection.LeftToRight,
        new Typeface(this.FontFamily, FontStyles.Normal, FontWeights.Normal, FontStretches.Normal), this.FontSize,
        Brushes.Black, VisualTreeHelper.GetDpi(this).PixelsPerDip).WidthIncludingTrailingWhitespace;

    private void LayoutDocument()
    {
        this.HorizontalScrollBarVisibility = this.preferences.WrapLines ? ScrollBarVisibility.Disabled : ScrollBarVisibility.Visible;
        this.Document.PageWidth = this.preferences.WrapLines ? double.NaN : Math.Max(Math.Max(1, this.ActualWidth - 20), this.widest + 12);
        if (this.tail) { this.MaxHeight = 340; this.MinHeight = 40; }
        this.wraps?.InvalidateVisual();
    }

    protected override void OnPreviewMouseLeftButtonDown(MouseButtonEventArgs e)
    {
        if (this.activate is not null && !IsScrollbar(e.OriginalSource as DependencyObject))
        {
            this.Focus();
            e.Handled = true;
            this.activate();
        }
        else { base.OnPreviewMouseLeftButtonDown(e); }
    }

    protected override void OnPreviewKeyDown(KeyEventArgs e)
    {
        if (this.activate is not null)
        {
            if (e.Key is Key.Space or Key.Enter) { this.activate(); e.Handled = true; }
            else if (e.Key != Key.Tab) { e.Handled = true; }
        }
        base.OnPreviewKeyDown(e);
    }

    protected override AutomationPeer OnCreateAutomationPeer() =>
        this.activate is null ? base.OnCreateAutomationPeer() : new TailPeer(this);

    protected override void OnGotKeyboardFocus(KeyboardFocusChangedEventArgs e)
    {
        base.OnGotKeyboardFocus(e);
        this.ShowFocus(true);
    }

    protected override void OnLostKeyboardFocus(KeyboardFocusChangedEventArgs e)
    {
        base.OnLostKeyboardFocus(e);
        this.ShowFocus(false);
    }

    /// <summary>The tail's focus indicator is its border; it never restyles the text.</summary>
    internal void ShowFocus(bool focused) =>
        this.BorderBrush = focused && this.activate is not null ? MainWindow.Blue : Brushes.Transparent;

    protected override void OnMouseEnter(MouseEventArgs e)
    {
        base.OnMouseEnter(e);
        if (this.activate is not null)
        {
            this.Background = MainWindow.Tint(MainWindow.Blue, 0.06);
            this.ShowRows(this.rows);
        }
    }

    protected override void OnMouseLeave(MouseEventArgs e)
    {
        base.OnMouseLeave(e);
        this.Background = Brushes.Transparent;
        if (this.activate is not null) { this.ShowRows(this.rows); }
    }

    private static bool IsScrollbar(DependencyObject? element)
    {
        while (element is not null)
        {
            if (element is ScrollBar) { return true; }
            element = element is Visual ? VisualTreeHelper.GetParent(element) : LogicalTreeHelper.GetParent(element);
        }

        return false;
    }

    private sealed class TailPeer(OutputTextView owner) : FrameworkElementAutomationPeer(owner), IInvokeProvider
    {
        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Button;
        protected override string GetClassNameCore() => "OutputTail";
        public override object? GetPattern(PatternInterface patternInterface) =>
            patternInterface == PatternInterface.Invoke ? this : base.GetPattern(patternInterface);
        public void Invoke() => owner.Dispatcher.Invoke(() => owner.activate?.Invoke());
    }
    private sealed class WrapAdorner(OutputTextView owner) : Adorner(owner)
    {
        protected override void OnRender(DrawingContext drawingContext)
        {
            this.IsHitTestVisible = false;
            owner.PaintedContinuations = 0;
            if (!owner.preferences.WrapLines) { return; }
            drawingContext.PushClip(new RectangleGeometry(new Rect(owner.RenderSize)));
            var visible = owner.GetPositionFromPoint(new Point(owner.gutter + 4, 1), true)?.Paragraph
                ?? owner.Document.Blocks.FirstBlock as Paragraph;
            for (var paragraph = visible; paragraph is not null; paragraph = paragraph.NextBlock as Paragraph)
            {
                var first = paragraph.ContentStart.GetLineStartPosition(0);
                if (first?.GetCharacterRect(LogicalDirection.Forward).Top > owner.ActualHeight) { break; }
                var next = first?.GetLineStartPosition(1);
                while (next is not null && next.CompareTo(paragraph.ContentEnd) < 0)
                {
                    var rect = next.GetCharacterRect(LogicalDirection.Forward);
                    if (rect.Top > owner.ActualHeight) { break; }
                    var glyph = new FormattedText("↪", CultureInfo.InvariantCulture, FlowDirection.LeftToRight,
                        new Typeface(owner.FontFamily, FontStyles.Normal, FontWeights.Normal, FontStretches.Normal),
                        11, MainWindow.Secondary, VisualTreeHelper.GetDpi(owner).PixelsPerDip);
                    drawingContext.DrawText(glyph, new Point(rect.Left - 20, rect.Top));
                    if (rect.Bottom >= 0) { owner.PaintedContinuations++; }
                    var following = next.GetLineStartPosition(1);
                    if (following is null || following.CompareTo(next) <= 0) { break; }
                    next = following;
                }
            }
            drawingContext.Pop();
        }
    }
}
