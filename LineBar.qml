import QtQuick

// A thin track with a thicker fill, 14 px tall, for the battery level.
Item {
  id: root

  required property var pal
  property real fraction: 0
  property color fill: pal.ac

  height: 14

  Rectangle {
    y: 6
    width: parent.width
    height: 2
    color: root.pal.ln
  }
  Rectangle {
    y: 5
    width: parent.width * Math.max(0, Math.min(1, root.fraction))
    height: 4
    color: root.fill
  }
}
