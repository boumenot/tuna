package runner

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"sync"
	"time"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/output"
	"github.com/mattn/go-isatty"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/proto"
)

const (
	// captureFlushInterval bounds how long captured output waits before
	// it is sent, including an unterminated line.
	captureFlushInterval = 2 * time.Second
	// captureQueue bounds the frames waiting to be sent; beyond it output
	// is dropped rather than slowing the command.
	captureQueue = 8
)

// captureDrain bounds how long the runner waits, after the command exited,
// for descendants that still hold its output open.
var captureDrain = 5 * time.Second

var streamNames = [2]string{"stdout", "stderr"}

type captureBatch struct {
	records []*pb.OutputRecord
	final   bool
}

// capture copies the command's non-terminal stdout and stderr through
// pipes: every read is forwarded first, unchanged, to the runner's own
// stream and then recorded as line records sent to the broker in frames.
// Capture failures are reported in the frames and never change the job.
type capture struct {
	r            *runner
	jobID, grant string
	start        time.Time // monotonic origin of record elapsed times
	modes        [2]pb.OutputCaptureMode
	dests        [2]io.Writer
	reads        [2]*os.File
	writes       [2]*os.File // the command's ends, closed after the start

	readers sync.WaitGroup
	queue   chan captureBatch
	sent    chan struct{} // closed when the sender returns
	stop    chan struct{} // ends the flush ticker
	cancel  context.CancelFunc

	mu         sync.Mutex
	closed     bool
	pending    []*pb.OutputRecord
	pendingRaw int
	partial    [2][]byte
	partialAt  [2]int64
	err        *string // the first capture failure
}

func isTerminal(w io.Writer) bool {
	f, ok := w.(*os.File)
	return ok && (isatty.IsTerminal(f.Fd()) || isatty.IsCygwinTerminal(f.Fd()))
}

// newCapture replaces cmd's non-terminal output streams with pipes. It
// never fails: a stream that cannot be piped is passed through and the
// failure is reported as a capture error.
func newCapture(r *runner, jobID, grant string, cmd *exec.Cmd) *capture {
	c := &capture{r: r, jobID: jobID, grant: grant, dests: [2]io.Writer{cmd.Stdout, cmd.Stderr},
		queue: make(chan captureBatch, captureQueue), sent: make(chan struct{}), stop: make(chan struct{})}
	for i := range c.dests {
		switch {
		case r.o.NoCapture:
			c.modes[i] = pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_OPTED_OUT
		case isTerminal(c.dests[i]):
			c.modes[i] = pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_TERMINAL
		default:
			c.modes[i] = pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_CAPTURED
			read, write, err := os.Pipe()
			if err != nil {
				c.fail(fmt.Sprintf("could not create the %s pipe: %v", streamNames[i], err))
				continue
			}
			c.reads[i], c.writes[i] = read, write
		}
	}
	if c.writes[0] != nil {
		cmd.Stdout = c.writes[0]
	}
	if c.writes[1] != nil {
		cmd.Stderr = c.writes[1]
	}
	return c
}

// started closes the runner's copies of the command's ends and begins
// copying; it is called once the command has started.
func (c *capture) started(ctx context.Context) {
	c.start = time.Now()
	for i := range c.writes {
		if c.writes[i] != nil {
			_ = c.writes[i].Close()
			c.writes[i] = nil
		}
		if c.reads[i] != nil {
			c.readers.Add(1)
			go c.copy(i)
		}
	}
	sctx, cancel := context.WithCancel(context.WithoutCancel(ctx))
	c.cancel = cancel
	go c.send(sctx, c.start)
	go c.tick()
}

// abort releases the pipes of a command that did not start.
func (c *capture) abort() {
	for i := range c.reads {
		for _, f := range []*os.File{c.reads[i], c.writes[i]} {
			if f != nil {
				_ = f.Close()
			}
		}
	}
}

func (c *capture) fail(message string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.failLocked(message)
}

func (c *capture) failLocked(message string) {
	if c.err == nil {
		if len(message) > 4096 {
			message = message[:4096]
		}
		c.err = &message
		c.r.logf("output capture for job %s: %s", c.jobID, message)
	}
}

func (c *capture) copy(i int) {
	defer c.readers.Done()
	read := c.reads[i]
	buf := make([]byte, 32<<10)
	for {
		n, err := read.Read(buf)
		if n > 0 {
			at := time.Since(c.start).Nanoseconds()
			if _, werr := c.dests[i].Write(buf[:n]); werr != nil {
				// As if the command had written to the stream directly:
				// closing the pipe makes its next write fail.
				c.r.logf("job %s: could not forward %s: %v", c.jobID, streamNames[i], werr)
				c.record(i, buf[:n], at)
				_ = read.Close()
				break
			}
			c.record(i, buf[:n], at)
		}
		if err != nil {
			if !errors.Is(err, io.EOF) && !errors.Is(err, os.ErrClosed) {
				c.fail(fmt.Sprintf("reading %s: %v", streamNames[i], err))
			}
			break
		}
	}
	c.mu.Lock()
	c.flushPartialLocked(i)
	c.mu.Unlock()
}

// record splits data into line records, at most MaxRecordBytes each.
func (c *capture) record(i int, data []byte, at int64) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.closed {
		return
	}
	for len(data) > 0 {
		if len(c.partial[i]) == 0 {
			c.partialAt[i] = at
		}
		segment, rest, newline := data, []byte(nil), false
		if j := bytes.IndexByte(data, '\n'); j >= 0 {
			segment, rest, newline = data[:j], data[j+1:], true
		}
		data = rest
		c.partial[i] = append(c.partial[i], segment...)
		for len(c.partial[i]) > output.MaxRecordBytes {
			c.emitLocked(i, c.partial[i][:output.MaxRecordBytes], false)
			c.partial[i] = append([]byte(nil), c.partial[i][output.MaxRecordBytes:]...)
			c.partialAt[i] = at
		}
		if newline {
			c.emitLocked(i, c.partial[i], true)
			c.partial[i] = c.partial[i][:0]
		}
	}
}

func (c *capture) flushPartialLocked(i int) {
	if len(c.partial[i]) > 0 {
		c.emitLocked(i, c.partial[i], false)
		c.partial[i] = c.partial[i][:0]
	}
}

func (c *capture) emitLocked(i int, data []byte, newline bool) {
	stream := pb.OutputStream_OUTPUT_STREAM_STDOUT
	if i == 1 {
		stream = pb.OutputStream_OUTPUT_STREAM_STDERR
	}
	c.pending = append(c.pending, &pb.OutputRecord{Stream: stream, ElapsedNs: c.partialAt[i],
		Data: bytes.Clone(data), Newline: newline})
	c.pendingRaw += len(data)
	if newline {
		c.pendingRaw++
	}
	if c.pendingRaw >= output.FlushRawBytes {
		c.cutLocked()
	}
}

// cutLocked queues the pending records without blocking the command.
func (c *capture) cutLocked() {
	if len(c.pending) == 0 {
		return
	}
	select {
	case c.queue <- captureBatch{records: c.pending}:
	default:
		c.failLocked("output was dropped because the broker did not keep up")
	}
	c.pending, c.pendingRaw = nil, 0
}

func (c *capture) tick() {
	ticker := time.NewTicker(captureFlushInterval)
	defer ticker.Stop()
	for {
		select {
		case <-c.stop:
			return
		case <-ticker.C:
			c.mu.Lock()
			if !c.closed {
				c.flushPartialLocked(0)
				c.flushPartialLocked(1)
				c.cutLocked()
			}
			c.mu.Unlock()
		}
	}
}

func (c *capture) info(started time.Time) *pb.OutputCapture {
	c.mu.Lock()
	defer c.mu.Unlock()
	info := &pb.OutputCapture{Stdout: c.modes[0], Stderr: c.modes[1], StartedAt: contract.Timestamp(started.UnixNano())}
	if c.err != nil {
		info.Error = proto.String(*c.err)
	}
	return info
}

// send delivers batches in order. After a failure it stops sending output
// and, at the end, reports the failure in a final frame.
func (c *capture) send(ctx context.Context, started time.Time) {
	defer close(c.sent)
	var seq uint64
	failed := false
	for batch := range c.queue {
		if failed && !batch.final {
			continue
		}
		var data []byte
		if !failed {
			var err error
			if data, err = output.Encode(batch.records); err != nil {
				c.fail("encoding output: " + err.Error())
				failed = true
			}
		}
		if failed {
			data = nil
		}
		duplicate, err := c.append(ctx, seq, data, batch.final, started)
		switch {
		case status.Code(err) == codes.Unimplemented:
			c.r.logf("broker does not support output capture; job %s's output is not captured", c.jobID)
			return
		case err != nil && !failed:
			// The frame may have been stored; the final frame reuses its
			// sequence and moves past it if it was.
			c.fail("sending output to the broker: " + describe(err))
			failed = true
			if batch.final {
				duplicate, err = c.append(ctx, seq, nil, true, started)
				if err == nil && duplicate {
					_, _ = c.append(ctx, seq+1, nil, true, started)
				}
			}
		case err == nil && duplicate && failed && batch.final:
			_, _ = c.append(ctx, seq+1, nil, true, started)
		case err == nil:
			seq++
		}
		if batch.final {
			return
		}
	}
}

func (c *capture) append(ctx context.Context, seq uint64, data []byte, final bool, started time.Time) (bool, error) {
	req := &pb.AppendOutputRequest{JobId: c.jobID, GrantId: c.grant, Runner: c.r.inc, Sequence: seq, Data: data,
		Capture: c.info(started), Final: final}
	resp, err := retry(ctx, c.r.o.ReconnectWindow, func(cc context.Context) (*pb.AppendOutputResponse, error) {
		return c.r.client.AppendOutput(cc, req)
	})
	return resp.GetDuplicate(), err
}

// finish waits for the command's output to close, bounded once the
// command has exited, and delivers the final frame before ctx ends.
func (c *capture) finish(ctx context.Context) {
	if c == nil {
		return
	}
	drained := make(chan struct{})
	go func() { c.readers.Wait(); close(drained) }()
	select {
	case <-drained:
	case <-time.After(captureDrain):
		c.fail("output was still open after the command exited; capture stopped")
		for _, read := range c.reads {
			if read != nil {
				_ = read.Close()
			}
		}
	}
	close(c.stop)
	c.mu.Lock()
	c.closed = true
	c.flushPartialLocked(0)
	c.flushPartialLocked(1)
	final := captureBatch{records: c.pending, final: true}
	c.pending = nil
	c.mu.Unlock()
	select {
	case c.queue <- final:
	case <-c.sent:
	case <-ctx.Done():
	}
	select {
	case <-c.sent:
	case <-ctx.Done():
		c.r.logf("job %s's captured output was not fully delivered", c.jobID)
	}
	c.cancel()
}
