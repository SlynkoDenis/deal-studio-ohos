'use strict'
// Fresh, explicit operation inputs; never imports or migrates an archived suite.
const counterProgram=`import * as ui from "std/ui"
@jsonable
class AppState { count: number; }
function init(): AppState { return {count: 0}; }
function add(state: AppState, value: number): AppState { return {count: state.count + 1}; }
function view(state: AppState): ui.View {
  return ui.AppTheme("clean", "Counter", [ui.Section("content", "", "", [
    ui.Text("body", ui.numberToString(state.count)), ui.Button("primary", "Add", "add", 0, true)
  ])]);
}`
const editedCounter=counterProgram.replace('count: 0','count: 5')
function editTask(){return {id:'counter-edit',input:{entry:'editProgram',prompt:'A small counter.',source:counterProgram,change:'Start the count at 5.'}}}
function screenTask(){return {id:'counter-screen',input:{entry:'buildScreen',prompt:'A small counter with a count and a button to increase it.'}}}
function screenDependency(role,input){
  if(role==='plan')return {value:JSON.stringify({title:'Counter',needs:[{type:'other',words:'a count and a button to increase it',what:'a count and a button to increase it'}]})}
  if(role==='lookup')return {value:''}
  if(role==='selector'){
    const body=JSON.parse(input.body),answers={}
    for(const [id,q] of Object.entries(body.questions)){
      const preferred=id.startsWith('does.')?(body.state.includes('c_count')?'yes':'no'):id==='theme'?'clean':id.startsWith('asked.')?'asked':id.startsWith('whose.')?'own':id==='real_data'?'false':'none'
      const choice=preferred in q.criteria?preferred:Object.keys(q.criteria)[0]
      answers[id]={type:'choice',choice,confidence:1,probabilities:{[choice]:1}}
    }
    return {value:JSON.stringify({answers})}
  }
  throw Error('Unexpected fixture dependency '+role)
}
const counterSection='<classes>\n</classes>\n<fields>\nc_count: number = 0;\n</fields>\n<functions>\nfunction c_add(state: AppState, value: number): AppState { return {c_count: state.c_count + 1}; }\n</functions>\n<view>\n{\nsections.push(ui.Text("default", ui.numberToString(state.c_count)));\nsections.push(ui.Button("primary", "Add", "c_add", 0, true));\n}\n</view>'
module.exports={editTask,editedCounter,screenTask,screenDependency,counterSection}
