#include "pdmconfig.h"
#include "canbackend.h"
#include "pdm_param_ids.h"

#include <QDateTime>
#include <QStringList>
#include <algorithm>
#include <utility>          // std::as_const

namespace {
constexpr quint8 CMD_READ  = 0x30;
constexpr quint8 CMD_WRITE = 0x31;
constexpr quint8 CMD_SAVE  = 0x32;
constexpr quint8 CMD_RESET = 0x33;
constexpr quint8 MSG_VALUE = 0xB0;
constexpr quint8 MSG_ACK   = 0xB1;

constexpr quint8 PAR_NODE_ID = 0x04;      // CANUPD_PAR_NODE_ID, common to every board
constexpr quint8 PAR_CAN_BITRATE = 0x0A;  // CANUPD_PAR_CAN_BITRATE, kbit/s, saved at once, used after a restart

constexpr quint8 ST_OK      = 0;
constexpr quint8 ST_FLASH   = 4;
constexpr quint8 ST_INVALID = 5;
constexpr quint8 ST_UNKNOWN = 6;

constexpr int NUM_OUTPUTS   = 9;          // H1 H2 H3 M1 M2 L1 L2 L3 L4
constexpr int WINDOW        = 6;          // requests waiting for an answer at the same time
constexpr int MAX_TRIES     = 3;
constexpr int TIMEOUT_MS    = 300;        // read / write
constexpr int SAVE_TIMEOUT  = 1500;       // the board writes its FRAM (about 80 ms)
constexpr int RESET_TIMEOUT = 2500;

qint64 nowMs() { return QDateTime::currentMSecsSinceEpoch(); }
}


PdmConfig::PdmConfig(CanBackend *can, QObject *parent)
    : QObject(parent), m_can(can)
{
    connect(m_can, &CanBackend::frameReceived, this, &PdmConfig::onFrame);

    m_timeoutTimer.setInterval(100);
    connect(&m_timeoutTimer, &QTimer::timeout, this, &PdmConfig::onTimeout);
    m_timeoutTimer.start();

    m_liveTimer.setInterval(200);
    connect(&m_liveTimer, &QTimer::timeout, this, &PdmConfig::readLive);

    m_retryTimer.setSingleShot(true);
    connect(&m_retryTimer, &QTimer::timeout, this, &PdmConfig::retryRead);
}


/* ============================================================================
 * Page opened / closed
 * ============================================================================ */

void PdmConfig::open(int node)
{
    if (node < 1 || node > 0x7F)
        return;

    if (m_node >= 0 && m_node != node)
        m_can->setExternalParams(m_node, false);

    m_node = node;
    m_can->setExternalParams(m_node, true);     // the answers of this node are ours
    emit nodeChanged();

    m_live.clear();
    m_liveWasOnline = false;
    m_liveSeen = false;
    m_retrying = false;
    m_restarted = false;
    m_liveTimer.start();
    readAll();
}

void PdmConfig::close()
{
    m_liveTimer.stop();
    m_retryTimer.stop();
    m_retrying = false;
    if (m_job != JobNone)
        finishJob(false, QString());
    if (m_node >= 0)
        m_can->setExternalParams(m_node, false);
    m_node = -1;
    emit nodeChanged();
}


/* ============================================================================
 * Read everything
 * ============================================================================ */

// Reads every parameter: the global ones, then every output.
// The inputs are not read yet (their tab comes later).
void PdmConfig::readAll()
{
    if (m_node < 0)
        return;

    m_retryTimer.stop();
    m_fullRead = true;

    m_board.clear();
    m_edit.clear();
    m_refused.clear();
    m_loaded = false;
    touch();

    QList<quint8> globals = { PAR_NODE_ID, PAR_CAN_BITRATE };
    for (int p = PDM_PAR_KEYPAD_ADDRESS; p <= PDM_PAR_TLM_PERIOD; ++p)    globals << quint8(p);
    for (int p = PDM_PAR_TEMP_WARNING;   p <= PDM_PAR_BATT_GAIN; ++p)     globals << quint8(p);
    for (int p = PDM_PAR_INFO_SOURCE;    p <= PDM_PAR_INFO_ACTIVE_NODE; ++p) globals << quint8(p);

    QList<Request> list;
    for (quint8 p : globals) {
        Request r;
        r.cmd = CMD_READ;
        r.param = p;
        list << r;
    }
    for (int out = 0; out < NUM_OUTPUTS; ++out) {
        for (int part = 0; part < 3; ++part) {             // name: 3 parts of 4 characters
            Request r;
            r.cmd = CMD_READ;
            r.param = PDM_PAR_OUT_NAME;
            r.index = quint8(out * 4 + part);
            list << r;
        }
        for (int p = PDM_PAR_OUT_USED; p <= PDM_PAR_OUT_CURRENT_GAIN; ++p) {
            Request r;
            r.cmd = CMD_READ;
            r.param = quint8(p);
            r.index = quint8(out);
            list << r;
        }
    }

    startJob(JobRead, list);
}


/* ============================================================================
 * Values for the page
 * ============================================================================ */

// int16 parameters: the board sends them sign-extended, the page wants negative numbers.
bool PdmConfig::isSigned16(int param)
{
    return (param >= PDM_PAR_TEMP_WARNING && param <= PDM_PAR_TEMP_ALERT_LED)
        || param == PDM_PAR_OUT_AN_ON || param == PDM_PAR_OUT_AN_OFF
        || param == PDM_PAR_AIN_P1_VALUE || param == PDM_PAR_AIN_P2_VALUE;
}

QVariant PdmConfig::value(int param, int index) const
{
    const quint32 k = key(param, index);
    if (m_edit.contains(k))
        return isSigned16(param) ? QVariant(int(qint32(m_edit.value(k)))) : QVariant(qint64(m_edit.value(k)));
    return boardValue(param, index);
}

QVariant PdmConfig::boardValue(int param, int index) const
{
    const quint32 k = key(param, index);
    if (!m_board.contains(k))
        return QVariant();                       // not received yet: undefined in QML
    return isSigned16(param) ? QVariant(int(qint32(m_board.value(k)))) : QVariant(qint64(m_board.value(k)));
}

bool PdmConfig::isChanged(int param, int index) const
{
    return m_edit.contains(key(param, index));
}

bool PdmConfig::isRefused(int param, int index) const
{
    return m_refused.contains(key(param, index));
}

/* ============================================================================
 * Checks: the same rules as Params_Check() in the firmware (pdm_params.c),
 * so a value that the board would refuse is shown in red at once, with the
 * reason, and is not sent.
 * ========================================================================== */
namespace {
const char *const OUT_LABEL[] = { "H1", "H2", "H3", "M1", "M2", "L1", "L2", "L3", "L4" };
QString amps(qint64 mA)   { return QString::number(mA / 1000.0, 'f', 1) + QStringLiteral(" A"); }
QString degC(qint64 dC)   { return QString::number(dC / 10.0, 'f', 1) + QStringLiteral(" \u00B0C"); }
QString volts(qint64 mV)  { return QString::number(mV / 1000.0, 'f', 2) + QStringLiteral(" V"); }
}

QString PdmConfig::problem(int param, int index) const
{
    const QVariant v = value(param, index);
    if (!v.isValid())
        return QString();
    const qint64 x = v.toLongLong();

    // Value of another parameter; "known" false while it is not read yet
    auto other = [this](int p, int i, bool *known) -> qint64 {
        const QVariant o = value(p, i);
        *known = o.isValid();
        return o.toLongLong();
    };
    bool k = false;

    switch (param) {
    /* ---- Currents of one output: open load < continuous <= inrush, continuous <= short ---- */
    case PDM_PAR_OUT_MAX_CURRENT: {
        if (x <= 0)
            return tr("The continuous current cannot be 0");
        if (x > 100000)
            return tr("The continuous current can be at most 100 A");
        const qint64 inrush = other(PDM_PAR_OUT_INRUSH_CURRENT, index, &k);
        if (k && inrush < x)
            return tr("The continuous current cannot be above the inrush (%1)").arg(amps(inrush));
        const qint64 shortA = other(PDM_PAR_OUT_SHORT_CIRCUIT, index, &k);
        if (k && shortA < x)
            return tr("The continuous current cannot be above the short circuit (%1)").arg(amps(shortA));
        const qint64 open = other(PDM_PAR_OUT_OPEN_LOAD, index, &k);
        if (k && open >= x)
            return tr("The continuous current must be above the open load (%1)").arg(amps(open));
        return QString();
    }
    case PDM_PAR_OUT_INRUSH_CURRENT: {
        if (x > 150000)
            return tr("The inrush can be at most 150 A");
        const qint64 mx = other(PDM_PAR_OUT_MAX_CURRENT, index, &k);
        if (k && x < mx)
            return tr("The inrush must be at least the continuous current (%1)").arg(amps(mx));
        return QString();
    }
    case PDM_PAR_OUT_SHORT_CIRCUIT: {
        if (x > 150000)
            return tr("The short circuit can be at most 150 A");
        const qint64 mx = other(PDM_PAR_OUT_MAX_CURRENT, index, &k);
        if (k && x < mx)
            return tr("The short circuit must be at least the continuous current (%1)").arg(amps(mx));
        return QString();
    }
    case PDM_PAR_OUT_OPEN_LOAD: {
        const qint64 mx = other(PDM_PAR_OUT_MAX_CURRENT, index, &k);
        if (k && x >= mx)
            return tr("The open load must be below the continuous current (%1)").arg(amps(mx));
        return QString();
    }
    case PDM_PAR_OUT_INRUSH_TIME:
        return x > 10000 ? tr("The inrush time can be at most 10 s") : QString();

    /* ---- Temperature: each level switches back on below its switch-off value ---- */
    case PDM_PAR_TEMP_LOW_OFF: case PDM_PAR_TEMP_MEDIUM_OFF: case PDM_PAR_TEMP_CRITICAL_OFF: {
        if (param == PDM_PAR_TEMP_CRITICAL_OFF && x > 1250)
            return tr("At most 125 \u00B0C");
        const qint64 on = other(param + 1, 0, &k);
        if (k && on >= x)
            return tr("Must be above the switch-on temperature (%1)").arg(degC(on));
        return QString();
    }
    case PDM_PAR_TEMP_LOW_ON: case PDM_PAR_TEMP_MEDIUM_ON: case PDM_PAR_TEMP_CRITICAL_ON: {
        const qint64 off = other(param - 1, 0, &k);
        if (k && x >= off)
            return tr("Must be below the switch-off temperature (%1)").arg(degC(off));
        return QString();
    }
    case PDM_PAR_TEMP_WARNING:
        return x < 0 ? tr("Cannot be below 0 \u00B0C") : QString();
    case PDM_PAR_TEMP_ALERT_LED:
        return (x < 0 || x > 1250) ? tr("Between 0 and 125 \u00B0C") : QString();

    /* ---- Battery: each level switches back on above its switch-off value ---- */
    case PDM_PAR_BATT_LOW_OFF: case PDM_PAR_BATT_MEDIUM_OFF: case PDM_PAR_BATT_CRITICAL_OFF: {
        if (param == PDM_PAR_BATT_CRITICAL_OFF && x < 6000)
            return tr("At least 6.00 V");
        const qint64 on = other(param + 1, 0, &k);
        if (k && on <= x)
            return tr("Must be below the switch-on voltage (%1)").arg(volts(on));
        return QString();
    }
    case PDM_PAR_BATT_LOW_ON: case PDM_PAR_BATT_MEDIUM_ON: case PDM_PAR_BATT_CRITICAL_ON: {
        if (param == PDM_PAR_BATT_LOW_ON && x > 16000)
            return tr("At most 16.00 V");
        const qint64 off = other(param - 1, 0, &k);
        if (k && x <= off)
            return tr("Must be above the switch-off voltage (%1)").arg(volts(off));
        return QString();
    }

    /* ---- Times, calibration, CAN ---- */
    case PDM_PAR_SHORT_CONFIRM:
        return (x < 10 || x > 1000) ? tr("Between 10 and 1000 ms") : QString();
    case PDM_PAR_OPENLOAD_CONFIRM:
        return (x < 50 || x > 5000) ? tr("Between 50 and 5000 ms") : QString();
    case PDM_PAR_OPENLOAD_DELAY:
        return x > 10000 ? tr("At most 10000 ms") : QString();
    case PDM_PAR_BATT_GAIN: case PDM_PAR_OUT_CURRENT_GAIN:
        return (x < 500 || x > 1500) ? tr("Between 0.500 and 1.500") : QString();
    case PDM_PAR_TLM_PERIOD:
        return (x < 20 || x > 1000) ? tr("Between 20 and 1000 ms") : QString();
    case PDM_PAR_TLM_BASE_ID:
        return (x == 0 || x + 0x13 >= 0x600) ? tr("Between 0x001 and 0x5EC (the last frame is this ID + 0x13)") : QString();
    case PDM_PAR_KEYPAD_BRIGHTNESS:
        return x > 100 ? tr("At most 100 %") : QString();
    default:
        return QString();
    }
}

QString PdmConfig::firstProblem() const
{
    // Values in the page: the ones read from the board and the ones changed
    QList<quint32> keys = m_board.keys();
    for (quint32 k : m_edit.keys())
        if (!m_board.contains(k))
            keys << k;
    std::sort(keys.begin(), keys.end());

    for (quint32 k : std::as_const(keys)) {
        const int param = int(k >> 8);
        const int index = int(k & 0xFF);
        const QString p = problem(param, index);
        if (p.isEmpty())
            continue;
        if (param >= PDM_PAR_OUT_NAME && param <= PDM_PAR_OUT_CURRENT_GAIN && index < 9)
            return QStringLiteral("%1: %2").arg(QLatin1String(OUT_LABEL[index]), p);
        return p;
    }
    return QString();
}

void PdmConfig::setValue(int param, int index, qint64 value)
{
    const quint32 k = key(param, index);
    const quint32 v = quint32(value);            // a negative number becomes its 32-bit form

    if (m_board.contains(k) && m_board.value(k) == v)
        m_edit.remove(k);                        // back to the value of the board: no change
    else
        m_edit.insert(k, v);

    m_refused.remove(k);
    touch();

    // Wrong with the other values: say why at once (the field is red)
    const QString p = problem(param, index);
    if (!p.isEmpty()) {
        const bool output = param >= PDM_PAR_OUT_NAME && param <= PDM_PAR_OUT_CURRENT_GAIN && index < 9;
        emit message(output ? QStringLiteral("%1: %2").arg(QLatin1String(OUT_LABEL[index]), p) : p, true);
    }
}


/* ============================================================================
 * Texts: a text is made of parts of 4 bytes (index = item x 4 + part)
 * ============================================================================ */

bool PdmConfig::textInfo(int param, TextInfo &info)
{
    switch (param) {
    case PDM_PAR_OUT_NAME:
    case PDM_PAR_DIN_NAME:
    case PDM_PAR_AIN_NAME:
        info = { 3, 12 };
        return true;
    case PDM_PAR_AIN_UNIT:
        info = { 2, 6 };
        return true;
    default:
        return false;
    }
}

QString PdmConfig::text(int param, int item) const
{
    TextInfo info;
    if (!textInfo(param, info))
        return QString();

    QByteArray bytes;
    for (int part = 0; part < info.parts; ++part) {
        const QVariant v = value(param, item * 4 + part);
        if (!v.isValid())
            return QString();                    // not complete yet
        const quint32 u = quint32(v.toLongLong());
        for (int i = 0; i < 4; ++i)
            bytes.append(char((u >> (8 * i)) & 0xFF));
    }
    const int end = bytes.indexOf('\0');
    return QString::fromUtf8(end >= 0 ? bytes.left(end) : bytes);
}

bool PdmConfig::isTextChanged(int param, int item) const
{
    TextInfo info;
    if (!textInfo(param, info))
        return false;
    for (int part = 0; part < info.parts; ++part)
        if (isChanged(param, item * 4 + part))
            return true;
    return false;
}

void PdmConfig::setText(int param, int item, const QString &text)
{
    TextInfo info;
    if (!textInfo(param, info))
        return;

    // The board keeps a '\0' at the end: at most length - 1 bytes (UTF-8).
    QString t = text;
    while (t.toUtf8().size() > info.length - 1)
        t.chop(1);

    QByteArray bytes = t.toUtf8();
    bytes = bytes.leftJustified(info.parts * 4, '\0');

    for (int part = 0; part < info.parts; ++part) {
        quint32 u = 0;
        for (int i = 0; i < 4; ++i)
            u |= quint32(quint8(bytes[part * 4 + i])) << (8 * i);
        setValue(param, item * 4 + part, u);
    }
}

void PdmConfig::discard()
{
    m_edit.clear();
    m_refused.clear();
    touch();
}


/* ============================================================================
 * Send, save, factory values, node
 * ============================================================================ */

void PdmConfig::sendChanges()
{
    if (m_node < 0 || busy())
        return;
    if (m_edit.isEmpty()) {
        emit message(tr("No changes to send"), false);
        return;
    }
    const QString bad = firstProblem();
    if (!bad.isEmpty()) {
        emit message(tr("Nothing sent, fix the value in red first. %1").arg(bad), true);
        return;
    }

    QList<quint32> keys = m_edit.keys();
    std::sort(keys.begin(), keys.end());         // same order as the parameter numbers

    QList<Request> list;
    for (quint32 k : keys) {
        if ((k >> 8) == PAR_NODE_ID)
            continue;                            // the node has its own button (setNode)
        Request r;
        r.cmd = CMD_WRITE;
        r.param = quint8(k >> 8);
        r.index = quint8(k & 0xFF);
        r.value = m_edit.value(k);
        list << r;
    }

    m_refused.clear();
    m_retryWrites.clear();
    m_passAccepted = 0;
    startJob(JobWrite, list);
}

void PdmConfig::save()
{
    if (m_node < 0 || busy())
        return;
    if (!m_edit.isEmpty()) {
        emit message(tr("Send the changes to the board first"), true);
        return;
    }
    Request r;
    r.cmd = CMD_SAVE;
    startJob(JobSave, { r });
}

void PdmConfig::factoryReset()
{
    if (m_node < 0 || busy())
        return;
    Request r;
    r.cmd = CMD_RESET;
    startJob(JobReset, { r });
}

void PdmConfig::setNode(int newNode)
{
    if (m_node < 0 || busy())
        return;
    if (newNode < 1 || newNode >= 0x7F) {
        emit message(tr("The node must be between 0x01 and 0x7E"), true);
        return;
    }
    m_newNode = newNode;
    Request r;
    r.cmd = CMD_WRITE;
    r.param = PAR_NODE_ID;
    r.value = quint32(newNode);
    startJob(JobNode, { r });
}


void PdmConfig::setOutput(int output, bool on)
{
    if (m_node < 0 || output < 0 || output >= NUM_OUTPUTS)
        return;

    // Sent outside the request queue: it must work while nothing else is going
    // on and needs no retry (the telemetry shows the new state at once).
    QByteArray d;
    d.append(char(CMD_WRITE));
    d.append(char(PDM_PAR_OUTPUT_CMD));
    d.append(char(output));
    d.append(char(0));
    d.append(char(on ? 1 : 0));
    d.append(3, char(0));
    if (!m_can->sendFrame(0x600u + quint32(m_node), d))
        emit message(tr("USB-CAN not connected"), true);
}


/* ============================================================================
 * Request engine
 * ============================================================================ */

int PdmConfig::progress() const
{
    if (m_total <= 0)
        return 0;
    return std::min(100, m_done * 100 / m_total);
}

void PdmConfig::startJob(Job job, const QList<Request> &list)
{
    m_job = job;
    m_queue = list;
    m_inFlight.clear();
    m_total = int(list.size());
    m_done = 0;
    m_failed = 0;
    emit stateChanged();
    pump();
}

void PdmConfig::send(Request &r)
{
    QByteArray d;
    d.append(char(r.cmd));
    if (r.cmd == CMD_READ || r.cmd == CMD_WRITE) {
        d.append(char(r.param));
        d.append(char(r.index));
    }
    if (r.cmd == CMD_WRITE) {
        d.append(char(0));
        for (int i = 0; i < 4; ++i)
            d.append(char((r.value >> (8 * i)) & 0xFF));
    }

    r.tries++;
    r.sentMs = nowMs();
    if (!m_can->sendFrame(0x600u + quint32(m_node), d))
        finishJob(false, tr("USB-CAN not connected"));
}

void PdmConfig::pump()
{
    if (m_job == JobNone)
        return;

    // Writes one at a time: the answer of a write does not tell its index, and a
    // refused value must not be followed by the next one before we know it.
    const int window = (m_job == JobRead) ? WINDOW : 1;

    while (m_job != JobNone && m_inFlight.size() < window && !m_queue.isEmpty()) {
        Request r = m_queue.takeFirst();
        m_inFlight.append(r);
        send(m_inFlight.last());
    }

    if (m_job == JobNone || !m_queue.isEmpty() || !m_inFlight.isEmpty())
        return;

    // Everything answered
    if (m_job == JobRead && !m_fullRead) {
        finishJob(true, QString());             // information values only: nothing else changes
        return;
    }
    if (m_job == JobRead) {
        m_loaded = (m_failed == 0);
        if (m_loaded) {
            QString text;
            if (m_restarted)
                text = tr("The board restarted: values read again");
            else if (m_retrying)
                text = tr("Values read");
            m_retrying = false;
            m_restarted = false;
            finishJob(true, text);
        } else {
            // Not every value arrived (board restarting, bus busy, ...): new try
            // in 5 s while the page is open. The message is shown only once.
            const QString text = m_retrying ? QString()
                : tr("%1 values did not arrive from the board: new try in 5 s").arg(m_failed);
            m_retrying = true;
            finishJob(false, text);
            m_retryTimer.start(5000);
        }
    } else if (m_job == JobWrite) {
        nextWritePass();
    }
}

// End of one pass of "Send to board". The values refused because they did not
// fit with the others are sent again, as long as the last pass changed something.
void PdmConfig::nextWritePass()
{
    if (!m_retryWrites.isEmpty() && m_passAccepted > 0) {
        m_queue = m_retryWrites;
        m_retryWrites.clear();
        m_passAccepted = 0;
        m_total += int(m_queue.size());
        emit stateChanged();
        pump();
        return;
    }

    for (const Request &r : std::as_const(m_retryWrites))
        m_refused.insert(key(r.param, r.index));
    m_retryWrites.clear();
    touch();

    if (!m_refused.isEmpty())
        finishJob(false, tr("%1 values refused by the board: they do not fit with the other values (red)")
                  .arg(m_refused.size()));
    else if (m_failed > 0)
        finishJob(false, tr("%1 values got no answer from the board").arg(m_failed));
    else
        finishJob(true, tr("Written to the board (not saved yet)"));
}

void PdmConfig::finishJob(bool ok, const QString &text)
{
    m_job = JobNone;
    m_queue.clear();
    m_inFlight.clear();
    emit stateChanged();
    if (!text.isEmpty())
        emit message(text, !ok);
}

void PdmConfig::onTimeout()
{
    if (m_job == JobNone || m_inFlight.isEmpty())
        return;

    const qint64 now = nowMs();

    for (int i = 0; i < m_inFlight.size(); ++i) {
        Request &r = m_inFlight[i];
        const int limit = (r.cmd == CMD_SAVE) ? SAVE_TIMEOUT
                        : (r.cmd == CMD_RESET) ? RESET_TIMEOUT : TIMEOUT_MS;
        if (now - r.sentMs < limit)
            continue;

        // Save and factory values are never sent twice
        if (r.cmd == CMD_SAVE || r.cmd == CMD_RESET || m_job == JobNode) {
            finishJob(false, tr("The board does not answer"));
            return;
        }

        if (r.tries < MAX_TRIES) {
            send(r);                             // again, same request
            if (m_job == JobNone)
                return;
        } else {
            m_inFlight.removeAt(i--);
            m_failed++;
            m_done++;
        }
    }

    // Read: the first requests got no answer at all (board off or restarting).
    // Stop here instead of sending 230 requests to nobody; new try in 5 s.
    if (m_job == JobRead && m_failed >= WINDOW && m_failed == m_done) {
        const QString text = m_retrying ? QString()
            : tr("The board does not answer: new try in 5 s");
        m_retrying = true;
        finishJob(false, text);
        m_retryTimer.start(5000);
        return;
    }

    emit stateChanged();
    pump();
}


/* ============================================================================
 * Answers of the board
 * ============================================================================ */

void PdmConfig::onFrame(quint32 id, const QByteArray &p)
{
    if (m_node < 0 || id != 0x680u + quint32(m_node) || p.isEmpty())
        return;

    const quint8 type = quint8(p[0]);
    if (type == MSG_VALUE && p.size() >= 8) {
        const quint32 v = quint32(quint8(p[4])) | (quint32(quint8(p[5])) << 8)
                        | (quint32(quint8(p[6])) << 16) | (quint32(quint8(p[7])) << 24);
        handleValue(quint8(p[1]), quint8(p[2]), v);
    } else if (type == MSG_ACK && p.size() >= 4 && quint8(p[2]) == PDM_PAR_OUTPUT_CMD) {
        // Answer to setOutput(): only a refusal is shown
        if (quint8(p[3]) == ST_UNKNOWN)
            emit message(tr("This firmware cannot switch the outputs from BusWrench"), true);
        else if (quint8(p[3]) != ST_OK)
            emit message(tr("Command refused: the output is not used"), true);
    } else if (type == MSG_ACK && p.size() >= 4) {
        handleAck(quint8(p[1]), quint8(p[2]), quint8(p[3]));
    }
}

void PdmConfig::handleValue(quint8 param, quint8 index, quint32 v)
{
    const quint32 k = key(param, index);
    m_board.insert(k, v);
    if (m_edit.contains(k) && m_edit.value(k) == v)
        m_edit.remove(k);                        // the board already has the value of the page

    for (int i = 0; i < m_inFlight.size(); ++i) {
        const Request &r = m_inFlight[i];
        if (r.cmd == CMD_READ && r.param == param && r.index == index) {
            m_inFlight.removeAt(i);
            m_done++;
            break;
        }
    }

    touch();
    emit stateChanged();
    pump();
}

void PdmConfig::handleAck(quint8 cmd, quint8 param, quint8 status)
{
    // The oldest request with this command and parameter: the board answers in order.
    int found = -1;
    for (int i = 0; i < m_inFlight.size(); ++i) {
        const Request &r = m_inFlight[i];
        if (r.cmd == cmd && (cmd == CMD_SAVE || cmd == CMD_RESET || r.param == param)) {
            found = i;
            break;
        }
    }
    if (found < 0)
        return;                                  // not ours (late answer of an old request)

    const Request r = m_inFlight.takeAt(found);
    m_done++;

    switch (cmd) {
    case CMD_READ:
        // Unknown parameter: an older firmware without it, not an error.
        if (status != ST_UNKNOWN)
            m_failed++;
        break;

    case CMD_WRITE:
        if (m_job == JobNode) {
            if (status == ST_OK) {
                m_board.insert(key(PAR_NODE_ID, 0), r.value);
                finishJob(true, QString());
                emit nodeSaved(int(r.value));
            } else {
                finishJob(false, tr("The board refused the node (code %1)").arg(status));
            }
            return;
        }
        if (status == ST_OK) {
            const quint32 k = key(r.param, r.index);
            m_board.insert(k, r.value);
            if (m_edit.value(k) == r.value)
                m_edit.remove(k);
            m_passAccepted++;
            touch();
        } else if (status == ST_INVALID) {
            Request again = r;
            again.tries = 0;
            m_retryWrites.append(again);         // maybe accepted after the others
        } else {
            m_refused.insert(key(r.param, r.index));
            m_failed++;
            touch();
        }
        break;

    case CMD_SAVE:
        if (status == ST_OK) {
            finishJob(true, tr("Saved in the memory of the board"));
            readInfo();                          // copy A/B and save counter have changed
        } else if (status == ST_FLASH)
            finishJob(false, tr("Memory error on the board: not saved"));
        else
            finishJob(false, tr("Not saved: some values do not fit together (code %1)").arg(status));
        return;

    case CMD_RESET:
        if (status == ST_OK) {
            finishJob(true, tr("Factory values restored and saved"));
            readAll();
        } else {
            finishJob(false, tr("Factory values not saved (code %1)").arg(status));
        }
        return;

    default:
        break;
    }

    emit stateChanged();
    pump();
}


/* ============================================================================
 * Live values (telemetry frames of the PDM)
 * ============================================================================
 *
 *   base + 0x00  alive, state, total current A x10, battery V x100, temperature x100 (signed)
 *   base + 0x10  H1..H3: status bits (0-2 on, 3-5 fault), currents A x10
 *   base + 0x11  M1, M2: status bits (0-1 on, 2-3 fault), currents A x10
 *   base + 0x12  L1, L2: same as M
 *   base + 0x13  L3, L4: same as M
 *   base + 0x01 ... 0x04  fault type of each output (one byte each)
 */
void PdmConfig::readLive()
{
    if (m_node < 0)
        return;

    const QVariant baseV = boardValue(PDM_PAR_TLM_BASE_ID, 0);
    const int base = baseV.isValid() ? baseV.toInt() : 0x300;

    auto bytesOf = [&](int offset, qint64 *age) {
        const QVariantMap f = m_can->busFrame(base + offset, false);
        QList<int> b;
        if (!f.value("seen").toBool())
            return b;
        if (age)
            *age = f.value("ageMs").toLongLong();
        for (const QVariant &x : f.value("bytes").toList())
            b << x.toInt();
        return b;
    };
    auto u16 = [](const QList<int> &b, int i) { return (i + 1 < b.size()) ? (b[i] | (b[i + 1] << 8)) : 0; };

    QVariantMap live;
    qint64 age = -1;
    const QList<int> st = bytesOf(0x00, &age);
    const bool online = (st.size() >= 8 && age >= 0 && age < 1000);
    live["online"] = online;

    // The telemetry stopped and started again: the board restarted. Its RAM
    // values may be different from the page (changes not saved are lost):
    // read everything again 1 s later, when the board has settled.
    if (online && !m_liveWasOnline && m_liveSeen && !busy()) {
        m_restarted = true;
        m_retryTimer.start(1000);
    }
    if (online)
        m_liveSeen = true;
    m_liveWasOnline = online;
    if (st.size() >= 8) {
        live["state"]   = st[1];
        live["totalA"]  = u16(st, 2) / 10.0;
        live["battV"]   = u16(st, 4) / 100.0;
        live["tempC"]   = qint16(u16(st, 6)) / 100.0;
    }

    // Outputs: frame, first output in the frame, number, bit of the first "fault" flag, fault frame
    struct Group { int frame; int first; int count; int faultBit; int faultFrame; };
    const Group groups[] = {
        { 0x10, 0, 3, 3, 0x01 },     // H1 H2 H3
        { 0x11, 3, 2, 2, 0x02 },     // M1 M2
        { 0x12, 5, 2, 2, 0x03 },     // L1 L2
        { 0x13, 7, 2, 2, 0x04 },     // L3 L4
    };

    QVariantList outputs;
    for (int i = 0; i < NUM_OUTPUTS; ++i)
        outputs << QVariantMap();

    for (const Group &g : groups) {
        const QList<int> s = bytesOf(g.frame, nullptr);
        const QList<int> f = bytesOf(g.faultFrame, nullptr);
        for (int n = 0; n < g.count; ++n) {
            QVariantMap o;
            if (!s.isEmpty()) {
                o["on"]      = bool(s[0] & (1 << n));
                o["fault"]   = bool(s[0] & (1 << (g.faultBit + n)));
                o["current"] = u16(s, 1 + n * 2) / 10.0;
            }
            if (n < f.size())
                o["faultType"] = f[n];
            outputs[g.first + n] = o;
        }
    }
    live["outputs"] = outputs;

    m_live = live;
    emit liveChanged();
}


/* ============================================================================
 * Information values only (source, save counter, layout version, active node)
 * ============================================================================
 * After a save the board writes the other FRAM copy and the counter grows:
 * only these 4 values are read again, the changes on the page are kept.
 */
void PdmConfig::readInfo()
{
    if (m_node < 0 || busy())
        return;

    QList<Request> list;
    for (int p = PDM_PAR_INFO_SOURCE; p <= PDM_PAR_INFO_ACTIVE_NODE; ++p) {
        Request r;
        r.cmd = CMD_READ;
        r.param = quint8(p);
        list << r;
    }
    m_fullRead = false;
    startJob(JobRead, list);
}


/* ============================================================================
 * Automatic read again (failed read, restart of the board)
 * ============================================================================ */
void PdmConfig::retryRead()
{
    if (m_node < 0)
        return;
    if (busy()) {
        m_retryTimer.start(1000);               // a job is running: try a bit later
        return;
    }
    readAll();
}
