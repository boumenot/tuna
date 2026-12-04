import com.sun.tools.attach.VirtualMachine;
import java.io.PrintWriter;
import java.util.Set;
import javax.management.MBeanServerConnection;
import javax.management.ObjectName;
import javax.management.openmbean.CompositeData;
import javax.management.remote.JMXConnector;
import javax.management.remote.JMXConnectorFactory;
import javax.management.remote.JMXServiceURL;

/** Benchmark helper for benchmark.py. Polls TLC's ModelChecker MBean and JVM GC/heap beans; invokes stop() at a wall-clock deadline. */
public class BenchmarkProbe {
    public static void main(String[] args) throws Exception {
        String pid = args[0];
        long stopAtMs = Long.parseLong(args[1]);
        String out = args[2];
        long intervalMs = Long.parseLong(args[3]);
        JMXConnector connector = null;
        MBeanServerConnection mbs = null;
        ObjectName tlc = new ObjectName("tlc2.tool:type=ModelChecker");
        long deadline = System.currentTimeMillis() + 30_000;
        while (mbs == null) {
            try {
                VirtualMachine vm = VirtualMachine.attach(pid);
                String url = vm.startLocalManagementAgent();
                vm.detach();
                connector = JMXConnectorFactory.connect(new JMXServiceURL(url));
                MBeanServerConnection candidate = connector.getMBeanServerConnection();
                if (candidate.isRegistered(tlc)) {
                    mbs = candidate;
                } else {
                    connector.close();
                    Thread.sleep(200);
                }
            } catch (Exception e) {
                if (System.currentTimeMillis() > deadline) throw e;
                Thread.sleep(200);
            }
        }
        System.out.println("attached_epoch_ms=" + System.currentTimeMillis());
        Set<ObjectName> gcs = mbs.queryNames(new ObjectName("java.lang:type=GarbageCollector,*"), null);
        ObjectName memory = new ObjectName("java.lang:type=Memory");
        boolean stopped = false;
        try (PrintWriter w = new PrintWriter(out)) {
            StringBuilder header = new StringBuilder(
                "epoch_ms,generated,distinct,queued,depth,heap_used,heap_committed,nonheap_used,stop_invoked");
            for (ObjectName gc : gcs) {
                String n = gc.getKeyProperty("name").replace(' ', '_');
                header.append(",").append(n).append("_count,").append(n).append("_ms");
            }
            w.println(header);
            w.flush();
            while (true) {
                long now = System.currentTimeMillis();
                StringBuilder row = new StringBuilder();
                try {
                    if (!stopped && now >= stopAtMs) {
                        mbs.invoke(tlc, "stop", null, null);
                        stopped = true;
                        System.out.println("stop_epoch_ms=" + now);
                    }
                    row.append(now)
                        .append(",").append(mbs.getAttribute(tlc, "StatesGenerated"))
                        .append(",").append(mbs.getAttribute(tlc, "DistinctStatesGenerated"))
                        .append(",").append(mbs.getAttribute(tlc, "StateQueueSize"))
                        .append(",").append(mbs.getAttribute(tlc, "Progress"));
                    CompositeData heap = (CompositeData) mbs.getAttribute(memory, "HeapMemoryUsage");
                    CompositeData nonHeap = (CompositeData) mbs.getAttribute(memory, "NonHeapMemoryUsage");
                    row.append(",").append(heap.get("used")).append(",").append(heap.get("committed"))
                        .append(",").append(nonHeap.get("used")).append(",").append(stopped ? 1 : 0);
                    for (ObjectName gc : gcs) {
                        row.append(",").append(mbs.getAttribute(gc, "CollectionCount"))
                            .append(",").append(mbs.getAttribute(gc, "CollectionTime"));
                    }
                } catch (Exception e) {
                    // Target JVM exited or unregistered its MBean.
                    break;
                }
                w.println(row);
                w.flush();
                long sleep = intervalMs - (System.currentTimeMillis() - now);
                if (!stopped) sleep = Math.min(sleep, stopAtMs - System.currentTimeMillis());
                if (sleep > 0) Thread.sleep(sleep);
            }
        } finally {
            try { if (connector != null) connector.close(); } catch (Exception ignored) { }
        }
        System.out.println(stopped ? "stop_invoked" : "stop_not_invoked");
    }
}
