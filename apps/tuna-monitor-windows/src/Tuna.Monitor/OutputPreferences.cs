using System.IO;
using System.Security;
using System.Windows;
using Microsoft.Win32;

namespace Tuna.Monitor;

internal sealed class OutputPreferences
{
    private const string Key = @"Software\Tuna\Monitor";
    private readonly bool persist;
    private OutputTimestampMode timestampMode;
    private bool wrapLines;
    private bool colors = true;

    public OutputPreferences(MonitorFixtureView? fixture = null)
    {
        this.persist = fixture is null;
        this.TimeZone = fixture is null ? TimeZoneInfo.Local : TimeZoneInfo.FindSystemTimeZoneById(fixture.OutputTimeZone);
        this.ScrollX = fixture?.OutputScrollX ?? 0;
        if (fixture is not null)
        {
            this.timestampMode = fixture.TimestampMode;
            this.wrapLines = fixture.WrapLines;
            this.colors = fixture.Colors;
            return;
        }
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(Key);
            this.timestampMode = Enum.TryParse<OutputTimestampMode>(key?.GetValue("TimestampMode") as string, out var mode) && Enum.IsDefined(mode)
                ? mode : OutputTimestampMode.Off;
            this.wrapLines = key?.GetValue("WrapLines") is int wrap && wrap == 1;
            this.colors = key?.GetValue("Colors") is not int colors || colors != 0;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or SecurityException)
        {
            ShowError(error);
        }
    }

    public event Action? Changed;

    public TimeZoneInfo TimeZone { get; }
    public double ScrollX { get; }

    public OutputTimestampMode TimestampMode
    {
        get => this.timestampMode;
        set
        {
            if (value == this.timestampMode) { return; }
            this.timestampMode = value;
            this.Save();
        }
    }

    public bool WrapLines
    {
        get => this.wrapLines;
        set
        {
            if (value == this.wrapLines) { return; }
            this.wrapLines = value;
            this.Save();
        }
    }

    public bool Colors
    {
        get => this.colors;
        set
        {
            if (value == this.colors) { return; }
            this.colors = value;
            this.Save();
        }
    }

    private void Save()
    {
        if (this.persist)
        {
            try
            {
                using var key = Registry.CurrentUser.CreateSubKey(Key);
                key.SetValue("TimestampMode", this.timestampMode.ToString());
                key.SetValue("WrapLines", this.wrapLines ? 1 : 0);
                key.SetValue("Colors", this.colors ? 1 : 0);
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException or SecurityException)
            {
                ShowError(error);
            }
        }
        this.Changed?.Invoke();
    }

    private static void ShowError(Exception error) =>
        MessageBox.Show($"Output preferences could not be saved or restored: {error.Message}", "Tuna Monitor", MessageBoxButton.OK, MessageBoxImage.Warning);
}
