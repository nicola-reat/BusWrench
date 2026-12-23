#ifndef SLCANDEVICE_H
#define SLCANDEVICE_H

#include <QCanBusDevice>
#include <QCanBusFrame>
#include <QElapsedTimer>
#include <QList>
#include <QQueue>
#include <QSerialPortInfo>
#include <QString>

class QSerialPort;
class QTimer;

/*
 * SlcanDevice
 * -----------
 * A USB-CAN adapter that speaks slcan (Lawicel protocol) on a serial port:
 * CANable 1.0 / 2.0, WeAct USB2CANFD and the like with the slcan firmware, and
 * the CAN_PDM through its own USB port.
 *
 * It is a QCanBusDevice like the PEAK plugin, so the rest of BusWrench
 * (updates, configuration pages, bus monitor) does not change.
 *
 * Pace of the frames sent
 *   The cheap adapters keep only 16 to 32 frames to send and do not confirm
 *   anything on the serial line: a whole update block (33 frames) written at
 *   once would lose the last frames. So BusWrench keeps at most 3 frames
 *   waiting in the adapter, using the time each frame needs on the bus at the
 *   chosen speed.
 *   The CAN_PDM answers every frame with "z" / "Z": with it the next frame
 *   goes as soon as the PDM has taken one (at most 3 not confirmed yet).
 *
 * Adapter that stops sending
 *   With automatic retransmission on (A1, needed: a frame that loses the
 *   arbitration must be sent again) a frame that no node acknowledges is
 *   repeated forever, and some adapters stop taking new frames. When frames
 *   are sent and nothing comes back for 300 ms the channel is closed and
 *   opened again (at most once a second).
 *
 * Speed
 *   QCanBusDevice::BitRateKey (bit/s): 125, 250, 500 or 1000 kbit/s. The
 *   CAN_PDM keeps its own saved speed: speedKbit() gives the one in use.
 */
class SlcanDevice : public QCanBusDevice
{
    Q_OBJECT

public:
    // One serial port that may be an slcan adapter.
    struct PortInfo {
        QString port;       // "COM5"
        QString label;      // "CANable 2.0", "ST virtual COM port (WeAct, CAN_PDM)"
        bool known = false; // USB IDs of an slcan adapter: tried by the automatic search
    };
    static QList<PortInfo> ports();

    explicit SlcanDevice(const QString &portName, bool knownAdapter = true, QObject *parent = nullptr);
    ~SlcanDevice() override;

    bool writeFrame(const QCanBusFrame &frame) override;
    QString interpretErrorFrame(const QCanBusFrame &) override { return QString(); }

    QString portName() const { return m_portName; }
    QString adapterName() const { return m_name; }      // after connectDevice()
    bool isPdm() const { return m_pdm; }
    int speedKbit() const { return m_kbit; }             // speed in use on the bus
    int pdmNode() const { return m_pdmNode; }            // node of the CAN_PDM, -1 for other adapters

protected:
    bool open() override;
    void close() override;

private:
    QByteArray command(const QByteArray &cmd, int timeoutMs);
    void onReadyRead();
    void handleLine(const QByteArray &line);
    void handleAck();
    void pump();
    void sendLine(const QByteArray &line);
    void reopenChannel();
    static QByteArray formatFrame(const QCanBusFrame &f);
    qint64 frameTimeNs(const QCanBusFrame &f) const;

    QString m_portName;
    bool m_knownAdapter = true;
    QSerialPort *m_serial = nullptr;
    QTimer *m_timer = nullptr;
    QElapsedTimer m_clock;

    QString m_name;
    bool m_pdm = false;
    int m_pdmNode = -1;
    int m_kbit = 500;

    QByteArray m_rx;                     // text received, not yet a full line
    QQueue<QCanBusFrame> m_queue;        // frames waiting to be written to the adapter

    // Pace
    int m_inFlight = 0;                  // CAN_PDM: frames not confirmed yet
    qint64 m_lastAckNs = 0;
    qint64 m_busBusyUntilNs = 0;         // other adapters: when the frames sent so far are on the bus
    qint64 m_lastRxNs = 0;
    qint64 m_lastReopenNs = 0;
    int m_sentSinceRx = 0;
};

#endif
