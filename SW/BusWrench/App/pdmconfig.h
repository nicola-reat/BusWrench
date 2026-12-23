#ifndef PDMCONFIG_H
#define PDMCONFIG_H

#include <QObject>
#include <QHash>
#include <QSet>
#include <QList>
#include <QVariant>
#include <QVariantMap>
#include <QTimer>

class CanBackend;

/*
 * PdmConfig - parameters of one CAN_PDM board, for the configuration page
 * ========================================================================
 *
 * What it does
 *   - reads every parameter of the board (PARAM_READ), a few at a time
 *   - keeps two copies: the values of the board and the changes made on the
 *     page; the page shows the change when there is one
 *   - "Send to board" writes only the changes (PARAM_WRITE). The board checks
 *     the whole configuration at every write and refuses a value that does not
 *     fit with the others (e.g. continuous current above the inrush current):
 *     the refused values are sent again after the others, until nothing more
 *     is accepted
 *   - save (PARAM_SAVE), factory values (PARAM_RESET), new node ID
 *   - live values from the telemetry frames of the PDM (base ID + 0x00 ... 0x13)
 *
 * Parameter numbers: pdm_param_ids.h (same file as the PDM firmware).
 * A parameter is identified by its number and its index (output, input, or
 * part of a text): key = param << 8 | index.
 *
 * Why a few at a time
 *   The PDM keeps at most 16 received frames and answers them every 10 ms:
 *   200 requests sent in a row would be mostly lost. Here at most WINDOW
 *   requests wait for an answer; every answer lets the next one go.
 *   A request without answer is sent again (3 tries).
 *
 * The answers of the board arrive through CanBackend::frameReceived().
 * CanBackend is told to leave the parameter answers of this node to us
 * (setExternalParams), so the gauge page does not react to them.
 */
class PdmConfig : public QObject
{
    Q_OBJECT

    Q_PROPERTY(int node READ node NOTIFY nodeChanged)
    Q_PROPERTY(bool busy READ busy NOTIFY stateChanged)
    Q_PROPERTY(int progress READ progress NOTIFY stateChanged)          // 0 ... 100
    Q_PROPERTY(bool loaded READ loaded NOTIFY stateChanged)             // every value received
    Q_PROPERTY(int changes READ changes NOTIFY valuesChanged)           // values changed on the page
    Q_PROPERTY(int revision READ revision NOTIFY valuesChanged)         // grows at every change: QML bindings use it
    Q_PROPERTY(QVariantMap live READ live NOTIFY liveChanged)

public:
    explicit PdmConfig(CanBackend *can, QObject *parent = nullptr);

    int node() const { return m_node; }
    bool busy() const { return m_job != JobNone; }
    int progress() const;
    bool loaded() const { return m_loaded; }
    int changes() const { return int(m_edit.size()); }
    int revision() const { return m_revision; }
    QVariantMap live() const { return m_live; }

    // Page opened for a board / page closed.
    Q_INVOKABLE void open(int node);
    Q_INVOKABLE void close();

    // Reads every parameter again (the changes not written are lost).
    Q_INVOKABLE void readAll();

    // Value shown on the page: the change if there is one, otherwise the value
    // of the board. undefined (invalid QVariant) if not received yet.
    Q_INVOKABLE QVariant value(int param, int index = 0) const;
    // Value of the board only.
    Q_INVOKABLE QVariant boardValue(int param, int index = 0) const;
    Q_INVOKABLE bool isChanged(int param, int index = 0) const;
    Q_INVOKABLE bool isRefused(int param, int index = 0) const;
    // Same checks as the firmware (Params_Check): "" if the value fits with
    // the others, otherwise the reason, for the red field and its tooltip.
    Q_INVOKABLE QString problem(int param, int index = 0) const;
    // Change of a value on the page (not sent yet). Equal to the board: no change.
    Q_INVOKABLE void setValue(int param, int index, qint64 value);

    // Texts (names): item = output or input number. Stored as parts of 4 bytes.
    Q_INVOKABLE QString text(int param, int item) const;
    Q_INVOKABLE bool isTextChanged(int param, int item) const;
    Q_INVOKABLE void setText(int param, int item, const QString &text);

    // Forgets the changes made on the page.
    Q_INVOKABLE void discard();

    // Writes the changes, saves, factory values, new node.
    Q_INVOKABLE void sendChanges();
    Q_INVOKABLE void save();
    Q_INVOKABLE void factoryReset();
    Q_INVOKABLE void setNode(int newNode);
    // Switches an output ON or OFF now, as a key press (not saved). An output
    // in fault is reset when it is switched ON.
    Q_INVOKABLE void setOutput(int output, bool on);

signals:
    void nodeChanged();
    void stateChanged();
    void valuesChanged();
    void liveChanged();
    // A message for the user (toast). error = red.
    void message(const QString &text, bool error);
    // The board saved a new node ID: it must be restarted to use it.
    void nodeSaved(int newNode);

private slots:
    void onFrame(quint32 id, const QByteArray &payload);
    void onTimeout();
    void readLive();
    void retryRead();
    void readInfo();                    // reads again only the 4 information values (after a save)

private:
    enum Job { JobNone, JobRead, JobWrite, JobSave, JobReset, JobNode };

    struct Request {
        quint8 cmd = 0;         // 0x30 read, 0x31 write, 0x32 save, 0x33 reset
        quint8 param = 0;
        quint8 index = 0;
        quint32 value = 0;
        int tries = 0;
        qint64 sentMs = 0;
    };

    static quint32 key(int param, int index) { return (quint32(param & 0xFF) << 8) | quint32(index & 0xFF); }

    void startJob(Job job, const QList<Request> &list);
    void pump();                                   // sends requests while there is room
    void send(Request &r);
    void finishJob(bool ok, const QString &text);
    void handleValue(quint8 param, quint8 index, quint32 value);
    void handleAck(quint8 cmd, quint8 param, quint8 status);
    void nextWritePass();
    void touch() { ++m_revision; emit valuesChanged(); }

    // Text descriptors: number of 4-byte parts and field length ('\0' included).
    struct TextInfo { int parts; int length; };
    static bool textInfo(int param, TextInfo &info);
    static bool isSigned16(int param);

    CanBackend *m_can = nullptr;
    int m_node = -1;

    QHash<quint32, quint32> m_board;    // values of the board
    QHash<quint32, quint32> m_edit;     // changes made on the page
    QString firstProblem() const;        // first value in red, with the output name ("H2: ...")
    QSet<quint32> m_refused;            // changes the board refused at the last "Send"

    Job m_job = JobNone;
    QList<Request> m_queue;             // waiting to be sent
    QList<Request> m_inFlight;          // sent, waiting for the answer
    int m_total = 0;                    // requests of the current job
    int m_done = 0;                     // answered
    int m_failed = 0;                   // no answer after 3 tries
    bool m_loaded = false;
    int m_revision = 0;

    // "Send to board": values refused in this pass, accepted in this pass
    QList<Request> m_retryWrites;
    int m_passAccepted = 0;
    int m_newNode = -1;

    QTimer m_timeoutTimer;              // checks the requests without answer
    QTimer m_liveTimer;                 // reads the telemetry frames
    QVariantMap m_live;

    // Automatic read again
    //   - a read that did not get every value: new try after 5 s, while the page is open
    //   - the board stopped sending telemetry and started again (restart): read
    //     again 1 s later, the values in its RAM may have changed
    QTimer m_retryTimer;
    bool m_retrying = false;            // a failed read is being tried again (one message only)
    bool m_liveWasOnline = false;       // telemetry seen at the previous check
    bool m_liveSeen = false;            // telemetry seen at least once since open()
    bool m_restarted = false;           // the next read follows a restart of the board
    bool m_fullRead = false;            // the read in progress is readAll() (not readInfo())
};

#endif // PDMCONFIG_H
