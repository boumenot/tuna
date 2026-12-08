package cli

import (
	"context"
	"fmt"
	"io"
	"os"
	"strconv"
	"strings"
	"time"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/mattn/go-isatty"
)

// timestampFlag is --timestamps (elapsed), --timestamps=wall or --timestamps=utc.
type timestampFlag string

func (f *timestampFlag) String() string   { return string(*f) }
func (f *timestampFlag) IsBoolFlag() bool { return true }
func (f *timestampFlag) Set(value string) error {
	switch value {
	case "true", "elapsed":
		*f = "elapsed"
	case "false":
		*f = ""
	case "wall", "utc":
		*f = timestampFlag(value)
	default:
		return fmt.Errorf("--timestamps takes elapsed, wall or utc")
	}
	return nil
}

// FormatBytes prints a size as the monitors do: bytes, whole KiB, or MiB
// and GiB to one decimal.
func FormatBytes(n int64) string {
	switch {
	case n < 1024:
		return fmt.Sprintf("%d B", n)
	case n < 1024*1024:
		return fmt.Sprintf("%.0f KiB", float64(n)/1024)
	case n < 1024*1024*1024:
		return fmt.Sprintf("%.1f MiB", float64(n)/(1024*1024))
	}
	return fmt.Sprintf("%.1f GiB", float64(n)/(1024*1024*1024))
}

func groupThousands(n int64) string {
	s := strconv.FormatInt(n, 10)
	for i := len(s) - 3; i > 0 && s[i-1] != '-'; i -= 3 {
		s = s[:i] + "," + s[i:]
	}
	return s
}

func sizes(s *pb.OutputSummary) string {
	text := FormatBytes(s.GetRawBytes()) + " raw · " + FormatBytes(s.GetStoredBytes()) + " stored"
	if s.GetSkippedRecords() > 0 {
		text += " · " + FormatBytes(s.GetSkippedBytes()) + " skipped"
	}
	return text
}

func captured(mode pb.OutputCaptureMode) bool {
	return mode == pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_CAPTURED
}

// CaptureStatus describes a job's captured output in one line; ok is false
// when the job has no capture record.
func CaptureStatus(s *pb.OutputSummary, finished bool) (string, bool) {
	if s == nil {
		return "", false
	}
	c := s.GetCapture()
	out, errs := c.GetStdout(), c.GetStderr()
	var parts []string
	switch {
	case s.ExpiredAt != nil:
		parts = append(parts, "Output expired", "30-day retention", sizes(s)+" (at capture)")
		return strings.Join(parts, " · "), true
	case !captured(out) && !captured(errs):
		if out == pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_OPTED_OUT || errs == pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_OPTED_OUT {
			return "Output not captured (opted out)", true
		}
		return "Not captured (terminal)", true
	}
	if c.Error != nil || (finished && !s.GetComplete()) {
		parts = append(parts, "Capture incomplete")
		if c.Error != nil {
			parts = append(parts, c.GetError())
		}
	} else if s.GetSkippedRecords() > 0 {
		parts = append(parts, "Truncated")
	}
	if captured(out) != captured(errs) {
		have, missing, mode := "stdout", "stderr", errs
		if captured(errs) {
			have, missing, mode = "stderr", "stdout", out
		}
		why := "terminal"
		if mode == pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_OPTED_OUT {
			why = "opted out"
		}
		parts = append(parts, "Partial capture: "+have+" only", missing+" not captured ("+why+")")
	}
	parts = append(parts, sizes(s))
	return strings.Join(parts, " · "), true
}

// SkippedMarker stands in for the evicted middle of the output.
func SkippedMarker(s *pb.OutputSummary) string {
	return "··· " + FormatBytes(s.GetSkippedBytes()) + ", " + groupThousands(s.GetSkippedLines()) + " lines skipped ···"
}

// FormatElapsed prints +M:SS.ffffff, or +H:MM:SS.ffffff from an hour.
func FormatElapsed(d time.Duration) string {
	if d < 0 {
		d = 0
	}
	us := d.Microseconds()
	h, m, s, f := us/3_600_000_000, us/60_000_000%60, us/1_000_000%60, us%1_000_000
	if h > 0 {
		return fmt.Sprintf("+%d:%02d:%02d.%06d", h, m, s, f)
	}
	return fmt.Sprintf("+%d:%02d.%06d", m, s, f)
}

type logOptions struct {
	streams    bool
	timestamps string
	tail       uint32
	stream     pb.OutputStream
	tint       bool
}

func isTerminal(w io.Writer) bool {
	f, ok := w.(*os.File)
	return ok && (isatty.IsTerminal(f.Fd()) || isatty.IsCygwinTerminal(f.Fd()))
}

// logPrinter writes output lines in index order, inserting the skipped
// marker where the retained output resumes after the evicted middle.
type logPrinter struct {
	w           io.Writer
	o           logOptions
	summary     *pb.OutputSummary
	prev        int64 // last printed index; -1 before the first
	midLine     bool  // the last record printed did not end its line
	midStream   pb.OutputStream
	markerShown bool
}

func (p *logPrinter) endLine() error {
	if p.midLine {
		p.midLine = false
		_, err := io.WriteString(p.w, "\n")
		return err
	}
	return nil
}

func (p *logPrinter) print(line *pb.OutputLine) error {
	s := p.summary
	gapStart, gapEnd := s.GetSkippedFromIndex(), s.GetSkippedFromIndex()+s.GetSkippedRecords()
	if !p.markerShown && s.GetSkippedRecords() > 0 && line.GetIndex() >= gapEnd &&
		(p.prev < int64(gapStart) && (p.prev >= 0 || p.o.tail == 0)) {
		p.markerShown = true
		if err := p.endLine(); err != nil {
			return err
		}
		if _, err := fmt.Fprintln(p.w, SkippedMarker(s)); err != nil {
			return err
		}
	}
	p.prev = int64(line.GetIndex())
	prefixed := p.o.streams || p.o.timestamps != ""
	if prefixed && p.midLine && p.midStream != line.GetStream() {
		if err := p.endLine(); err != nil {
			return err
		}
	}
	var b strings.Builder
	if prefixed && !p.midLine {
		switch p.o.timestamps {
		case "elapsed":
			b.WriteString(FormatElapsed(line.GetElapsed().AsDuration()) + " ")
		case "wall":
			b.WriteString(line.GetAt().AsTime().Local().Format("15:04:05.000000") + " ")
		case "utc":
			b.WriteString(line.GetAt().AsTime().UTC().Format("15:04:05.000000Z") + " ")
		}
		if p.o.streams {
			if line.GetStream() == pb.OutputStream_OUTPUT_STREAM_STDERR {
				b.WriteString("err │ ")
			} else {
				b.WriteString("out │ ")
			}
		}
	}
	tint := p.o.tint && line.GetStream() == pb.OutputStream_OUTPUT_STREAM_STDERR && line.GetText() != ""
	if tint {
		b.WriteString("\x1b[31m")
	}
	b.WriteString(line.GetText())
	if tint {
		b.WriteString("\x1b[0m")
	}
	if line.GetNewline() {
		b.WriteString("\n")
	}
	p.midLine, p.midStream = !line.GetNewline(), line.GetStream()
	_, err := io.WriteString(p.w, b.String())
	return err
}

// printLogs pages through a job's retained output.
func printLogs(ctx context.Context, client pb.ControlServiceClient, job string, o logOptions, stdout, stderr io.Writer) error {
	req := &pb.GetJobOutputRequest{JobId: job, Tail: o.tail, Stream: o.stream}
	if o.tail == 0 {
		req.Limit = 10000
	}
	var p *logPrinter
	for {
		resp, err := client.GetJobOutput(ctx, req)
		if err != nil {
			return err
		}
		if resp.Summary == nil {
			_, err := fmt.Fprintln(stderr, "tuna: no output was captured for this job")
			return err
		}
		if p == nil {
			p = &logPrinter{w: stdout, o: o, summary: resp.Summary, prev: -1}
		}
		for _, line := range resp.Lines {
			if err := p.print(line); err != nil {
				return err
			}
		}
		if o.tail != 0 || !resp.More {
			if err := p.endLine(); err != nil {
				return err
			}
			// A filtered stream may have nothing after the skipped middle.
			if s := resp.Summary; o.tail == 0 && !p.markerShown && s.GetSkippedRecords() > 0 && p.prev < int64(s.GetSkippedFromIndex()) {
				if _, err := fmt.Fprintln(stdout, SkippedMarker(s)); err != nil {
					return err
				}
			}
			c := resp.Summary.GetCapture()
			if resp.Summary.ExpiredAt != nil || (!captured(c.GetStdout()) && !captured(c.GetStderr())) || c.Error != nil {
				text, _ := CaptureStatus(resp.Summary, true)
				_, err := fmt.Fprintln(stderr, "tuna:", text)
				return err
			}
			return nil
		}
		req.StartIndex = resp.NextIndex
	}
}

// printCaptureDetails adds the capture status and the last lines to job
// details; a broker without output support adds nothing.
func printCaptureDetails(w io.Writer, summary *pb.OutputSummary, lines []*pb.OutputLine, finished bool) error {
	text, ok := CaptureStatus(summary, finished)
	if !ok {
		return nil
	}
	if _, err := fmt.Fprintf(w, "  Capture: %s\n", text); err != nil {
		return err
	}
	if len(lines) == 0 {
		return nil
	}
	if _, err := fmt.Fprintf(w, "  Output (last %d lines):\n", len(lines)); err != nil {
		return err
	}
	var b strings.Builder
	p := &logPrinter{w: &b, summary: summary, prev: -1, o: logOptions{tail: uint32(len(lines))}}
	for _, line := range lines {
		if err := p.print(line); err != nil {
			return err
		}
	}
	if err := p.endLine(); err != nil {
		return err
	}
	for _, line := range strings.SplitAfter(b.String(), "\n") {
		if line == "" {
			continue
		}
		if _, err := io.WriteString(w, "  "+line); err != nil {
			return err
		}
	}
	return nil
}
