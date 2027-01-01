package scheduler

import (
	"math"
	"time"
)

type windowsLoadAverage struct {
	last     time.Time
	averages [3]float64
}

func (w *windowsLoadAverage) update(at time.Time, busy float64, processors uint32, queue float64) ([3]float64, bool) {
	if processors == 0 || math.IsNaN(busy) || busy < 0 || busy > 1 {
		return [3]float64{}, false
	}
	if queue < 0 || queue > math.MaxUint32 || math.Trunc(queue) != queue {
		queue = 0
	}
	load := busy*float64(processors) + queue
	if w.last.IsZero() {
		w.averages = [3]float64{load, load, load}
	} else {
		elapsed := at.Sub(w.last)
		if elapsed <= 0 {
			return [3]float64{}, false
		}
		for i, window := range [...]time.Duration{time.Minute, 5 * time.Minute, 15 * time.Minute} {
			weight := -math.Expm1(-float64(elapsed) / float64(window))
			w.averages[i] += weight * (load - w.averages[i])
		}
	}
	w.last = at
	return w.averages, true
}

func (w *windowsLoadAverage) sample(at time.Time, busy float64, processors uint32, queue float64) (Sample, bool) {
	loads, ok := w.update(at, busy, processors, queue)
	if !ok {
		return Sample{}, false
	}
	return Sample{
		ProcessorCount: processors,
		LoadAverage1m:  loads[0],
		LoadAverage5m:  loads[1],
		LoadAverage15m: loads[2],
		CPULoadPercent: loads[0] / float64(processors) * 100,
	}, true
}
