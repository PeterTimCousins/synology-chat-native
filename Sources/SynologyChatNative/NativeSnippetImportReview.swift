import SwiftUI

struct NativeSnippetImportReview:View {
    let proposal:NativeSnippetImportProposal
    let accept:()->Void
    let cancel:()->Void
    private var preview:String { NativeSnippetDraft.preview(proposal.imported.content) }
    var body:some View {
        VStack(alignment:.leading,spacing:14) {
            Label("Import text file",systemImage:"doc.text").labelStyle(NativeDialogTitleStyle()).nativeDialogTitle()
            Text(proposal.imported.filename).font(.nativeHeading).lineLimit(2).truncationMode(.middle)
            Text("\(proposal.imported.lineCount) \(proposal.imported.lineCount == 1 ? "line" : "lines") · \(proposal.imported.content.utf8.count.formatted()) bytes · \(NativeSnippetLanguage.forFilename(proposal.imported.filename).title)").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
            NativeCodeEditor(text:.constant(preview),filename:proposal.imported.filename,editable:false,label:"Imported snippet preview").frame(minHeight:180,maxHeight:.infinity)
                .clipShape(RoundedRectangle(cornerRadius:8))
            if NativeSnippetDraft.previewIsTruncated(proposal.imported.content) {
                Text("Preview limited to 12 lines or 12,000 characters. The editor will contain the full file.")
                    .font(.nativeDetail).foregroundColor(NativeChatColors.muted)
            }
            Text(proposal.replacesCurrentCode ? "This replaces the current filename and code. Your description is kept. Nothing is sent until you choose Send or Save in the editor." : "This fills in the filename and code. Your description is kept. Nothing is sent until you choose Send in the editor.")
                .font(.nativeInterface).foregroundColor(NativeChatColors.muted).fixedSize(horizontal:false,vertical:true)
            HStack { Spacer();Button("Cancel",action:cancel).keyboardShortcut(.cancelAction);Button("Use this file",action:accept).buttonStyle(NativeSendButtonStyle()).keyboardShortcut(.defaultAction) }
        }.padding(20).frame(width:640,height:500).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance()
    }
}
