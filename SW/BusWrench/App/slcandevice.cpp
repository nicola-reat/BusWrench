#include "slcandevice.h"

#include <QSerialPort>
#include <QTimer>
#include <QDebug>
#include <QRegularExpression>

namespace {

constexpr int MAX_WAITING      = 3;          // frames waiting in the adapter at most
constexpr qint64 ACK_TIMEOUT_NS  = 500'000'000;   // CAN_PDM: a lost "z" does not block the queue
constexpr qint64 SILENT_NS       = 300'000'000;   // frames sent, nothing back: reopen the channel
constexpr qint64 REOPEN_GAP_NS   = 1'000'000'000;
constexpr double BUS_MARGIN      = 1.5;      // the adapter is never as fast as the bus

// USB IDs of the slcan adapters tried by the automatic search.
struct KnownId { quint16 vid, pid; const char *label; const char *name; };
const KnownId KNOWN[] = {
    { 0x16D0, 0x117E, "CANable 2.0", "CANable 2.0" },
    { 0xAD50, 0x60C4, "CANable", "CANable" },
    // Also used by every ST virtual COM port: the answer to "V" is checked too.
    { 0x0483, 0x5740, "ST virtual COM port (WeAct, CAN_PDM)", "slcan adapter" },
};
constexpr quint16 ST_VID = 0x0483;

const KnownId *knownId(const QString &port)
{
    const QSerialPortInfo i(port);
    if (!i.hasVendorIdentifier() || !i.hasProductIdentifier())
        return nullptr;
    for (const KnownId &k : KNOWN)
        if (i.vendorIdentifier() == k.vid && i.productIdentifier() == k.pid)
            return &k;
    return nullptr;
}

const char *speedCode(int kbit)
{
    switch (kbit) {
    case 10:   return "S0";
    case 20:   return "S1";
    case 50:   return "S2";
    case 100:  return "S3";
    case 125:  return "S4";
    case 250:  return "S5";
    case 500:  return "S6";
    case 1000: return "S8";
    default:   return nullptr;
    }
}

int hexValue(char c)
{
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    return -1;
}

bool parseHex(const QByteArray &s, int from, int n, quint32 *out)
{
    if (from + n > s.size())
        return false;
    quint32 v = 0;
    for (int i = 0; i < n; ++i) {
        const int h = hexValue(s[from + i]);
        if (h < 0)
            return false;
        v = (v << 4) | quint32(h);
    }
    *out = v;
    return true;
}

} // namespace

/* ============================================================================
 * Serial ports
 * ========================================================================== */
QList<SlcanDevice::PortInfo> SlcanDevice::ports()
{
    QList<PortInfo> list;
    const auto infos = QSerialPortInfo::availablePorts();
    for (const QSerialPortInfo &i : infos) {
        PortInfo p;
        p.port = i.portName();
        p.label = i.description();
        if (i.hasVendorIdentifier() && i.hasProductIdentifier()) {
            for (const KnownId &k : KNOWN) {
                if (i.vendorIdentifier() == k.vid && i.productIdentifier() == k.pid) {
                    p.label = QString::fromLatin1(k.label);
                    p.known = true;
                    break;
                }
            }
        }
        list.append(p);
    }
    return list;
}

SlcanDevice::SlcanDevice(const QString &portName, bool knownAdapter, QObject *parent)
    : QCanBusDevice(parent), m_portName(portName), m_knownAdapter(knownAdapter)
{
    m_name = portName;
}

SlcanDevice::~SlcanDevice()
{
    if (m_serial && m_serial->isOpen())
        m_serial->close();
}

/* ============================================================================
 * Open / close
 * ========================================================================== */

// Sends one command and waits for its answer: a line ended by "\r", or the
// error character "\a". Returns the answer without the "\r" ("\a" on error,
// empty if nothing came back).
QByteArray SlcanDevice::command(const QByteArray &cmd, int timeoutMs)
{
    m_serial->write(cmd + '\r');
    m_serial->waitForBytesWritten(100);

    QByteArray answer;
    QElapsedTimer t;
    t.start();
    while (t.elapsed() < timeoutMs) {
        if (!m_serial->waitForReadyRead(int(qMax<qint64>(1, timeoutMs - t.elapsed()))))
            continue;
        answer += m_serial->readAll();
        // Skip the frames that may arrive meanwhile: look for a line that is not a frame
        while (true) {
            const int bell = answer.indexOf('\a');
            const int cr = answer.indexOf('\r');
            if (bell >= 0 && (cr < 0 || bell < cr))
                return QByteArray("\a");
            if (cr < 0)
                break;
            const QByteArray line = answer.left(cr);
            answer.remove(0, cr + 1);
            if (!line.isEmpty() && (line[0] == 't' || line[0] == 'T' || line[0] == 'r' || line[0] == 'R'))
                continue;
            return line;
        }
    }
    return QByteArray();
}

bool SlcanDevice::open()
{
    const int bitRate = configurationParameter(QCanBusDevice::BitRateKey).toInt();
    m_kbit = bitRate > 0 ? bitRate / 1000 : 500;

    m_serial = new QSerialPort(m_portName, this);
    m_serial->setBaudRate(115200);           // ignored by USB adapters, needed by the others
    if (!m_serial->open(QIODevice::ReadWrite)) {
        setError(tr("Cannot open %1: %2").arg(m_portName, m_serial->errorString()),
                 QCanBusDevice::ConnectionError);
        delete m_serial;
        m_serial = nullptr;
        return false;
    }
    m_serial->setDataTerminalReady(true);
    m_serial->clear();

    // Empty any half-written command, then close the channel if it was left open
    m_serial->write("\r\r\r");
    m_serial->waitForBytesWritten(100);
    command("C", 100);
    m_serial->clear(QSerialPort::Input);

    // Who is there?
    const QByteArray v = command("V", 400);
    if (v.startsWith("VCAN_PDM")) {
        // "VCAN_PDM 1.2.0, 250 kbit/s, node 30"
        m_pdm = true;
        const QString text = QString::fromLatin1(v.mid(1));
        const auto kbit = QRegularExpression(QStringLiteral("(\\d+) kbit/s")).match(text);
        if (kbit.hasMatch())
            m_kbit = kbit.captured(1).toInt();
        const auto node = QRegularExpression(QStringLiteral("node ([0-9A-Fa-f]+)")).match(text);
        if (node.hasMatch())
            m_pdmNode = node.captured(1).toInt(nullptr, 16);
        const auto ver = QRegularExpression(QStringLiteral("CAN_PDM ([0-9.]+)")).match(text);
        m_name = QStringLiteral("CAN_PDM %1 (0x%2) · %3")
                     .arg(ver.hasMatch() ? ver.captured(1) : QString(),
                          QString::number(m_pdmNode, 16).toUpper().rightJustified(2, '0'),
                          m_portName);
    } else {
        // A plain slcan adapter. In the automatic search, an ST virtual COM
        // port that does not answer "V" is not an slcan adapter (for example
        // another ST board on USB): leave it alone.
        const KnownId *k = knownId(m_portName);
        if (m_knownAdapter && v.isEmpty() && k && k->vid == ST_VID) {
            setError(tr("%1 does not answer as an slcan adapter").arg(m_portName),
                     QCanBusDevice::ConnectionError);
            close();
            return false;
        }
        m_name = QStringLiteral("%1 · %2")
                     .arg(k ? QString::fromLatin1(k->name) : QStringLiteral("slcan adapter"), m_portName);

        const char *code = speedCode(m_kbit);
        if (!code || command(code, 200) == "\a") {
            setError(tr("The adapter does not accept %1 kbit/s").arg(m_kbit),
                     QCanBusDevice::ConfigurationError);
            close();
            return false;
        }
        // Automatic retransmission on (WeAct starts with it off). Adapters
        // without this command answer with an error: not a problem.
        command("A1", 100);
    }

    const QByteArray o = command("O", 300);
    if (o == "\a") {
        setError(tr("The adapter refused to open the channel"), QCanBusDevice::ConnectionError);
        close();
        return false;
    }

    connect(m_serial, &QSerialPort::readyRead, this, &SlcanDevice::onReadyRead);
    connect(m_serial, &QSerialPort::errorOccurred, this, [this](QSerialPort::SerialPortError e) {
        if (e == QSerialPort::ResourceError || e == QSerialPort::PermissionError) {
            // Cable unplugged, or the board restarted (CAN_PDM)
            setError(tr("Adapter lost: %1").arg(m_serial->errorString()),
                     QCanBusDevice::ConnectionError);
            close();
        }
    });

    m_timer = new QTimer(this);
    m_timer->setTimerType(Qt::PreciseTimer);
    m_timer->setInterval(1);
    connect(m_timer, &QTimer::timeout, this, &SlcanDevice::pump);
    m_timer->start();

    m_clock.start();
    m_lastRxNs = m_lastAckNs = m_clock.nsecsElapsed();
    m_inFlight = 0;
    m_busBusyUntilNs = 0;
    m_sentSinceRx = 0;

    qDebug() << "slcan adapter:" << m_name << m_kbit << "kbit/s" << (m_pdm ? "(CAN_PDM)" : "");
    setState(QCanBusDevice::ConnectedState);
    return true;
}

void SlcanDevice::close()
{
    if (m_timer) {
        m_timer->stop();
        m_timer->deleteLater();
        m_timer = nullptr;
    }
    m_queue.clear();
    if (m_serial) {
        m_serial->disconnect(this);
        if (m_serial->isOpen()) {
            m_serial->write("C\r");
            m_serial->waitForBytesWritten(50);
            m_serial->close();
        }
        m_serial->deleteLater();
        m_serial = nullptr;
    }
    setState(QCanBusDevice::UnconnectedState);
}

/* ============================================================================
 * Frames to the adapter
 * ========================================================================== */
QByteArray SlcanDevice::formatFrame(const QCanBusFrame &f)
{
    const bool ext = f.hasExtendedFrameFormat();
    const bool rtr = f.frameType() == QCanBusFrame::RemoteRequestFrame;
    const QByteArray data = f.payload().left(8);
    QByteArray s;
    s += ext ? (rtr ? 'R' : 'T') : (rtr ? 'r' : 't');
    s += QByteArray::number(f.frameId(), 16).toUpper().rightJustified(ext ? 8 : 3, '0');
    s += char('0' + data.size());
    if (!rtr)
        s += data.toHex().toUpper();
    return s;
}

// Time of one frame on the bus, with bit stuffing and the space between frames
qint64 SlcanDevice::frameTimeNs(const QCanBusFrame &f) const
{
    const int bytes = qMin<int>(8, f.payload().size());
    const int bits = (f.hasExtendedFrameFormat() ? 67 : 47) + 8 * bytes;
    const double withStuffing = bits * 1.2 + 3;
    return qint64(withStuffing * 1e6 / qMax(1, m_kbit) * BUS_MARGIN);
}

bool SlcanDevice::writeFrame(const QCanBusFrame &frame)
{
    if (state() != QCanBusDevice::ConnectedState || !m_serial)
        return false;
    if (!frame.isValid() || frame.frameType() == QCanBusFrame::ErrorFrame || frame.hasFlexibleDataRateFormat()) {
        setError(tr("Frame not supported by slcan"), QCanBusDevice::WriteError);
        return false;
    }
    m_queue.enqueue(frame);
    pump();
    return true;
}

void SlcanDevice::sendLine(const QByteArray &line)
{
    m_serial->write(line + '\r');
}

void SlcanDevice::pump()
{
    if (!m_serial)
        return;
    const qint64 now = m_clock.nsecsElapsed();
    qint64 written = 0;

    if (m_pdm) {
        // The PDM confirms every frame: at most MAX_WAITING not confirmed
        if (m_inFlight > 0 && now - m_lastAckNs > ACK_TIMEOUT_NS)
            m_inFlight = 0;                 // a confirmation was lost: go on
        while (!m_queue.isEmpty() && m_inFlight < MAX_WAITING) {
            sendLine(formatFrame(m_queue.dequeue()));
            if (m_inFlight == 0)
                m_lastAckNs = now;
            ++m_inFlight;
            ++written;
        }
    } else {
        // No confirmations: the time each frame needs on the bus
        while (!m_queue.isEmpty()) {
            const QCanBusFrame &f = m_queue.head();
            const qint64 t = frameTimeNs(f);
            if (m_busBusyUntilNs - now >= MAX_WAITING * t)
                break;                      // enough frames waiting in the adapter
            sendLine(formatFrame(m_queue.dequeue()));
            m_busBusyUntilNs = qMax(m_busBusyUntilNs, now) + t;
            ++m_sentSinceRx;
            ++written;
        }

        // Frames sent and silence: the adapter may be stuck on a frame that
        // nobody acknowledges. Closing and opening the channel empties it.
        if (m_sentSinceRx > 0 && now - m_lastRxNs > SILENT_NS && now - m_lastReopenNs > REOPEN_GAP_NS)
            reopenChannel();
    }

    if (written > 0) {
        m_serial->flush();
        emit framesWritten(written);
    }
}

void SlcanDevice::reopenChannel()
{
    qDebug() << "slcan: no answer for 300 ms, channel closed and opened again";
    m_lastReopenNs = m_clock.nsecsElapsed();
    m_sentSinceRx = 0;
    m_busBusyUntilNs = 0;
    m_serial->write("C\rA1\rO\r");
    m_serial->flush();
}

/* ============================================================================
 * Frames from the adapter
 * ========================================================================== */
void SlcanDevice::onReadyRead()
{
    m_rx += m_serial->readAll();
    m_lastRxNs = m_clock.nsecsElapsed();
    m_sentSinceRx = 0;

    QList<QCanBusFrame> frames;
    int start = 0;
    for (int i = 0; i < m_rx.size(); ++i) {
        const char c = m_rx[i];
        if (c == '\a') {
            // Error: for the CAN_PDM a frame not taken (still a confirmation)
            if (m_pdm)
                handleAck();
            start = i + 1;
        } else if (c == '\r' || c == '\n') {
            const QByteArray line = m_rx.mid(start, i - start);
            start = i + 1;
            if (line.isEmpty())
                continue;
            const char k = line[0];
            if (k == 'z' || k == 'Z') {
                handleAck();
                continue;
            }
            if (k != 't' && k != 'T' && k != 'r' && k != 'R')
                continue;                   // answers to C / O / A1 after a reopen

            const bool ext = (k == 'T' || k == 'R');
            const bool rtr = (k == 'r' || k == 'R');
            const int idLen = ext ? 8 : 3;
            quint32 id = 0, dlc = 0;
            if (!parseHex(line, 1, idLen, &id) || !parseHex(line, 1 + idLen, 1, &dlc) || dlc > 8)
                continue;
            QByteArray data;
            if (!rtr) {
                // Data, then maybe a timestamp (4 digits) that is not used
                if (line.size() < 2 + idLen + int(dlc) * 2)
                    continue;
                data = QByteArray::fromHex(line.mid(2 + idLen, int(dlc) * 2));
            }
            QCanBusFrame f(id, data);
            f.setExtendedFrameFormat(ext);
            if (rtr)
                f.setFrameType(QCanBusFrame::RemoteRequestFrame);
            f.setTimeStamp(QCanBusFrame::TimeStamp::fromMicroSeconds(m_clock.nsecsElapsed() / 1000));
            frames.append(f);
        }
    }
    m_rx.remove(0, start);
    if (m_rx.size() > 4096)
        m_rx.clear();                       // garbage without line ends

    if (!frames.isEmpty())
        enqueueReceivedFrames(frames);
    if (m_pdm && !m_queue.isEmpty())
        pump();
}

void SlcanDevice::handleAck()
{
    if (m_inFlight > 0)
        --m_inFlight;
    m_lastAckNs = m_clock.nsecsElapsed();
}
