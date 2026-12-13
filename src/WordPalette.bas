Attribute VB_Name = "WordPaletteCommands"
Option Explicit

' A local, user-invoked Word command. No document-open hooks or clipboard.
Private Const Bridge As String = "WordPalette.applescript"
Private Const DataTag As String = "<pkg:binaryData>"
Private Const EndTag As String = "</pkg:binaryData>"
Private Const ImageType As String = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/image"
Private Const InputLimit As Long = 25165824
Private Const ResultLimit As Long = 33554432
Private inEditor As Boolean

Public Sub WordPaletteOnAction(ByVal control As Office.IRibbonControl)
    EditSelectedPicture
End Sub

Public Sub EditSelectedPicture()
    Dim doc As Document, first As Range, nowSelected As Range
    Dim position As Long, payload As String, answer As String, reason As String
    Dim before As String, after As String, refreshed As String, oldHeight As Single, oldWidth As Single
    If inEditor Then Exit Sub
    inEditor = True
    On Error GoTo failed
    reason = "select"
    If Documents.Count = 0 Then GoTo rejected
    Set doc = ActiveDocument
    Set first = ChosenPicture(doc, reason)
    If first Is Nothing Then GoTo rejected
    position = first.Start
    oldHeight = first.InlineShapes(1).Height
    oldWidth = first.InlineShapes(1).Width
    If Not ReadImage(first, payload, before, after, reason) Then GoTo rejected
    before = vbNullString
    after = vbNullString
    reason = "bridge"
    answer = AppleScriptTask(Bridge, "editImage", payload)
    If answer = "CANCEL" Then GoTo finished
    If Left$(answer, 6) = "ERROR:" Then
        MsgBox Left$(Mid$(answer, 7), 380), vbExclamation, "Word Palette"
        GoTo finished
    End If
    If Left$(answer, 14) <> "OK:iVBORw0KGgo" Or Len(answer) < 80 Or Len(answer) > ResultLimit + 3 Then GoTo rejected

    ' Word regenerates rsid/anchor IDs on each export. Verify the actual
    ' selection and image bytes; take all layout attributes from a fresh read.
    reason = "changed"
    If Documents.Count = 0 Then GoTo rejected
    If Not (ActiveDocument Is doc) Then GoTo rejected
    Set nowSelected = ChosenPicture(doc, reason)
    If nowSelected Is Nothing Then GoTo rejected
    If nowSelected.Start <> position Or first.Start <> position Then GoTo rejected
    If nowSelected.InlineShapes(1).Height <> oldHeight Or nowSelected.InlineShapes(1).Width <> oldWidth Then GoTo rejected
    If Not ReadImage(nowSelected, refreshed, before, after, reason) Then GoTo rejected
    reason = "changed"
    If StrComp(payload, refreshed, vbBinaryCompare) <> 0 Then GoTo rejected
    payload = vbNullString
    refreshed = vbNullString
    reason = "write"
    ' One native Word mutation = one Undo. Never delete the old picture first.
    nowSelected.InsertXML before & Mid$(answer, 4) & after
    On Error Resume Next
    doc.Range(position, position + 1).InlineShapes(1).Select
    On Error GoTo 0
    GoTo finished
rejected:
    ShowReason reason
finished:
    inEditor = False
    Exit Sub
failed:
    inEditor = False
    ShowReason reason
End Sub

Private Function ChosenPicture(ByVal doc As Document, ByRef reason As String) As Range
    Dim selected As Range
    If doc.ReadOnly Or doc.ProtectionType <> wdNoProtection Or doc.TrackRevisions Then
        reason = "protected"
        Exit Function
    End If
    If Selection.Type <> wdSelectionInlineShape Then
        If Selection.Type = wdSelectionShape Then reason = "object"
        Exit Function
    End If
    Set selected = Selection.Range.Duplicate
    If selected.End - selected.Start <> 1 Or selected.InlineShapes.Count <> 1 Then Exit Function
    If selected.StoryType <> wdMainTextStory Or selected.InlineShapes(1).Type <> wdInlineShapePicture Then
        reason = "object"
        Exit Function
    End If
    If selected.Revisions.Count > 0 Or selected.Fields.Count > 0 Then
        reason = "protected"
        Exit Function
    End If
    Set ChosenPicture = selected
End Function

' Match the native Flat OPC emitted for a single embedded raster. Reject
' ambiguous payloads rather than guessing by index in the saved document.
Private Function ReadImage(ByVal selected As Range, ByRef raw As String, ByRef prefix As String, ByRef suffix As String, ByRef reason As String) As Boolean
    Dim xml As String, firstByte As Long, endByte As Long
    Dim partStart As Long, header As String, media As String, mime As String
    Dim blip As String, rid As String, rel As String, pngPath As String
    reason = "object"
    ' Use the selected inline object's own range. On Word for Mac a
    ' duplicate of Selection.Range can export an empty initial paragraph.
    xml = Selection.InlineShapes(1).Range.WordOpenXML
    firstByte = InStr(1, xml, DataTag)
    If firstByte = 0 Then Exit Function
    firstByte = firstByte + Len(DataTag)
    endByte = InStr(firstByte, xml, EndTag)
    If endByte <= firstByte Or InStr(endByte, xml, DataTag) > 0 Then Exit Function
    If endByte - firstByte > 26000000 Then
        reason = "large"
        Exit Function
    End If
    partStart = InStrRev(xml, "<pkg:part ", firstByte)
    If partStart = 0 Then Exit Function
    header = OpeningTag(xml, partStart)
    media = Attr(header, "pkg:name")
    mime = Attr(header, "pkg:contentType")
    If Left$(media, 12) <> "/word/media/" Then Exit Function
    If mime <> "image/png" And mime <> "image/jpeg" And mime <> "image/bmp" Then Exit Function
    If InStr(1, xml, "<wp:inline") = 0 Or InStr(1, xml, " r:link=") > 0 Then Exit Function
    blip = OpeningTag(xml, InStr(1, xml, "<a:blip "))
    rid = Attr(blip, "r:embed")
    If Len(rid) = 0 Or InStr(InStr(1, xml, "<a:blip ") + 1, xml, "<a:blip ") > 0 Then Exit Function
    rel = OpeningTag(xml, InStr(1, xml, "<Relationship Id=""" & rid & """ Type=""" & ImageType & """"))
    If Len(rel) = 0 Or Attr(rel, "TargetMode") <> "" Then Exit Function
    If "/word/" & Attr(rel, "Target") <> media Then Exit Function

    raw = Mid$(xml, firstByte, endByte - firstByte)
    raw = Replace(Replace(raw, vbCr, ""), vbLf, "")
    If Len(raw) > InputLimit Then
        reason = "large"
        Exit Function
    End If
    If Len(raw) = 0 Or Len(raw) Mod 4 <> 0 Then Exit Function
    prefix = Left$(xml, firstByte - 1)
    suffix = Mid$(xml, endByte)
    If mime <> "image/png" Then
        If InStr(1, prefix, rel) = 0 Or InStrRev(media, ".") < 14 Then Exit Function
        pngPath = Left$(media, InStrRev(media, ".")) & "png"
        prefix = Replace(prefix, header, Replace(Replace(header, media, pngPath), mime, "image/png"), 1, 1)
        prefix = Replace(prefix, rel, Replace(rel, Mid$(media, 7), Mid$(pngPath, 7)), 1, 1)
    End If
    ReadImage = True
End Function

Private Function OpeningTag(ByRef xml As String, ByVal pos As Long) As String
    Dim last As Long
    If pos < 1 Then Exit Function
    last = InStr(pos, xml, ">")
    If last >= pos And last - pos < 4096 Then OpeningTag = Mid$(xml, pos, last - pos + 1)
End Function

Private Function Attr(ByVal tag As String, ByVal key As String) As String
    Dim pos As Long, last As Long
    pos = InStr(1, tag, " " & key & "=""")
    If pos = 0 Then Exit Function
    pos = pos + Len(key) + 3
    last = InStr(pos, tag, """")
    If last > pos Then Attr = Mid$(tag, pos, last - pos)
End Function

Private Sub ShowReason(ByVal code As String)
    Dim hint As String
    On Error Resume Next
    hint = AppleScriptTask(Bridge, "messageFor", code)
    If Len(hint) = 0 Then hint = "Word Palette: local component unavailable. Please run Install.command again."
    MsgBox hint, vbExclamation, "Word Palette"
End Sub
