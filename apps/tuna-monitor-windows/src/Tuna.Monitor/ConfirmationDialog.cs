using System.Windows;
using System.Windows.Controls;

namespace Tuna.Monitor;

internal sealed class ConfirmationDialog : Window
{
    private readonly CheckBox suppressFuturePrompts = new()
    {
        Content = "Do not prompt me again",
        Margin = new Thickness(0, 12, 0, 0),
    };

    public ConfirmationDialog(Confirmation confirmation)
    {
        this.Title = confirmation.Title;
        this.SizeToContent = SizeToContent.WidthAndHeight;
        this.ResizeMode = ResizeMode.NoResize;
        this.WindowStartupLocation = WindowStartupLocation.CenterOwner;
        this.ShowInTaskbar = false;
        this.FontFamily = new System.Windows.Media.FontFamily("Segoe UI");
        this.FontSize = 13;

        var confirm = new Button { Content = confirmation.ConfirmTitle, Padding = new Thickness(12, 3, 12, 3), Margin = new Thickness(0, 0, 8, 0) };
        confirm.Click += (_, _) => this.DialogResult = true;
        var keep = new Button { Content = confirmation.KeepTitle, Padding = new Thickness(12, 3, 12, 3), IsDefault = true, IsCancel = true };
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 14, 0, 0) };
        buttons.Children.Add(confirm);
        buttons.Children.Add(keep);

        var body = new StackPanel { Margin = new Thickness(16), MaxWidth = 460 };
        body.Children.Add(new TextBlock { Text = confirmation.Title, FontWeight = FontWeights.SemiBold, FontSize = 14, TextWrapping = TextWrapping.Wrap });
        body.Children.Add(new TextBlock { Text = confirmation.Message, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 6, 0, 0) });
        body.Children.Add(this.suppressFuturePrompts);
        body.Children.Add(buttons);
        this.Content = body;
    }

    public bool SuppressFuturePrompts => this.suppressFuturePrompts.IsChecked == true;
}
